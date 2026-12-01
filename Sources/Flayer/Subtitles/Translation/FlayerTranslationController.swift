import Foundation
#if canImport(Translation)
import Translation
#endif

public struct FlayerTranslationConfiguration: Sendable {
    public var deepLXEndpoint: URL?
    public var deepLXTokenAccount: String?
    public var outputDirectory: URL?
    public var persistentCacheEnabled: Bool
    public var cacheDirectory: URL?
    public var glossary: [SubtitleGlossaryEntry]
    public var layout: SubtitleTranslationOptions
    /// The OpenAI-compatible service. nil: read the preferences (`OpenAICompatiblePreferences`) when a job starts.
    public var openAICompatible: OpenAICompatibleConfiguration?
    public init(deepLXEndpoint: URL? = nil, deepLXTokenAccount: String? = nil,
                outputDirectory: URL? = nil, persistentCacheEnabled: Bool = true,
                cacheDirectory: URL? = nil, glossary: [SubtitleGlossaryEntry] = [],
                layout: SubtitleTranslationOptions = .init(translateWholeCue: true),
                openAICompatible: OpenAICompatibleConfiguration? = nil) {
        self.openAICompatible = openAICompatible
        self.deepLXEndpoint = deepLXEndpoint; self.deepLXTokenAccount = deepLXTokenAccount
        self.outputDirectory = outputDirectory; self.persistentCacheEnabled = persistentCacheEnabled
        self.cacheDirectory = cacheDirectory; self.glossary = glossary; self.layout = layout
    }
}

public enum OpenAICompatibleConnectionResult: Equatable, Sendable {
    case succeeded
    case failed(FlayerError, availableModelIDs: [String])
}

/// Implements the unchanged frontend contract. No UI prompt or player dependency
/// appears in this service; the coordinator supplies embedded-export/load callbacks.
@MainActor
public final class FlayerTranslationController: FlayerTranslationServicing {
    public typealias TrackExporter = @MainActor (FlayerTrackID) async throws -> URL
    public typealias OutputLoader = @MainActor (URL) async throws -> Void
    typealias ResultRecorder = @MainActor (_ output: URL, _ source: URL, _ language: String, _ engine: FlayerTranslationEngine,
                                         _ ownerGeneration: UInt64, _ stagingFolder: URL?) throws -> Void
    public typealias TranslatorFactory = @MainActor (FlayerTranslationEngine, String, String) async throws -> any SubtitleTextTranslating
    public let model: FlayerPlayerModel
    public var configuration: FlayerTranslationConfiguration
    public var exportTrack: TrackExporter?
    public var loadOutput: OutputLoader?
    var recordOutput: ResultRecorder?
    var retainStagedSources: (@MainActor () -> [TranscriptionScratchFiles])?
    public var mediaIdentity: @MainActor () -> String?
    /// Optional deterministic/custom engine injection; production uses Apple/DeepLX.
    public var translatorFactory: TranslatorFactory?
    private let credentials: any TranslationCredentialStoring
    /// Where the address and the model name of the OpenAI-compatible engine are read from (a suite in tests).
    var preferences: UserDefaults = .standard
    private let playbackItem: PlaybackItemState?
    private var jobGenerations: [UUID: UInt64] = [:]
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var appleSessions: [String: any SubtitleTextTranslating] = [:]
    private var reservedOutputs: [URL: UUID] = [:]

    public init(model: FlayerPlayerModel, configuration: FlayerTranslationConfiguration = .init(),
                credentials: any TranslationCredentialStoring = TranslationCredentialStore(),
                exportTrack: TrackExporter? = nil, loadOutput: OutputLoader? = nil,
                mediaIdentity: @escaping @MainActor () -> String? = { nil }, playbackItem: PlaybackItemState? = nil) {
        self.model = model; self.configuration = configuration; self.credentials = credentials
        self.exportTrack = exportTrack; self.loadOutput = loadOutput; self.mediaIdentity = mediaIdentity
        self.playbackItem = playbackItem
    }
    deinit { for task in tasks.values { task.cancel() } }

    private var currentGeneration: UInt64 { playbackItem?.generation ?? 0 }

    /// Observes both the current playback generation and changes to its jobs.
    public var currentItemJobs: [FlayerTranslationJob] {
        let generation = currentGeneration
        return model.translationJobs.filter { jobGenerations[$0.id] == generation }
    }

    func discardObsoleteTerminalJobs() {
        let generation = currentGeneration
        let obsolete = Set(model.translationJobs.lazy.filter {
            self.jobGenerations[$0.id] != generation && !Self.isActive($0.state)
        }.map(\.id))
        guard !obsolete.isEmpty else { return }
        for id in obsolete { jobGenerations[id] = nil }
        model.translationJobs.removeAll { obsolete.contains($0.id) }
    }

    @discardableResult
    func registerJob(_ job: FlayerTranslationJob) -> UInt64 {
        let generation = currentGeneration
        jobGenerations[job.id] = generation
        model.translationJobs.append(job)
        return generation
    }

    public func appleLanguageStatus(source: String, target: String) async -> FlayerAppleLanguageStatus {
        guard Self.validLanguage(source), source.lowercased() != "auto", Self.validLanguage(target), target.lowercased() != "auto" else { return .unsupported }
        #if canImport(Translation)
        if #available(macOS 15.0, *) {
            switch await LanguageAvailability().status(from: Locale.Language(identifier: source), to: Locale.Language(identifier: target)) {
            case .installed: return .installed
            case .supported: return .downloadable
            case .unsupported: return .unsupported
            @unknown default: return .unsupported
            }
        }
        #endif
        return .unsupported
    }

    #if canImport(Translation)
    /// macOS 15+ frontend supplies the session obtained from .translationTask.
    /// Download permissions remain with the system's UI, never this background job.
    @available(macOS 15.0, *)
    public func installAppleSession(_ session: TranslationSession, source: String, target: String) {
        appleSessions[Self.languagePair(source, target)] = AppleSubtitleTranslator(session: session)
    }
    public func removeAppleSessions() { appleSessions.removeAll() }
    /// Drops the session of one language pair; the frontend calls it when the view that provided the session goes away.
    public func removeAppleSession(source: String, target: String) { appleSessions[Self.languagePair(source, target)] = nil }
    #endif

    /// Suspends until the job has ended (finished, failed or cancelled). Returns at once for an unknown or ended job.
    /// A frontend that owns a view-bound engine session keeps that view's task alive by awaiting this.
    public func waitForTranslation(_ id: UUID) async {
        await tasks[id]?.value
    }

    public func testDeepLX(endpoint: URL, tokenAccount: String?) async throws {
        DeepLXConfiguration.retryDeferredLegacyMigration(defaults: preferences, credentials: credentials)
        do {
            let provider = try DeepLXSubtitleTranslator(configuration: .init(endpoint: endpoint, tokenAccount: tokenAccount, maximumRetries: 0), credentials: credentials)
            let result = try await provider.translate("Hi", sourceLanguage: "en", targetLanguage: "de")
            guard !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw SubtitleTranslationError.invalidResponse }
        } catch { throw Self.flayerError(error) }
    }

    /// The configuration a job with the OpenAI-compatible engine would use: the explicit one, else the stored preferences.
    /// Throws the human-readable failure when nothing usable is stored.
    func resolvedOpenAICompatible(configuration: FlayerTranslationConfiguration) throws -> OpenAICompatibleConfiguration {
        if let explicit = configuration.openAICompatible { return explicit }
        guard let stored = try OpenAICompatiblePreferences.configuration(defaults: preferences) else { throw SubtitleTranslationError.openAI(.invalidAddress) }
        return stored
    }

    /// Fetches the models for the current address with its saved key. An unsupported route is a normal result.
    /// Other failures throw a localized FlayerError. Cancellation throws CancellationError.
    public func listOpenAICompatibleModels(baseURL: String, session: URLSession? = nil) async throws -> OpenAICompatibleModelListing {
        do {
            return try await OpenAICompatibleSubtitleTranslator.listModels(baseURL: baseURL, credentials: credentials, session: session)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Self.openAICompatibleSettingsError(error)
        }
    }

    /// Sends one fixed short sentence. If the model is missing, tries one list request for recovery.
    public func checkOpenAICompatibleConnection(_ configuration: OpenAICompatibleConfiguration,
                                                session: URLSession? = nil) async -> OpenAICompatibleConnectionResult {
        if Task.isCancelled { return .failed(Self.flayerError(CancellationError()), availableModelIDs: []) }
        retryOpenAICompatibleKeyAccess(account: configuration.keyAccount)
        let translator = OpenAICompatibleSubtitleTranslator(configuration: configuration, credentials: credentials, session: session)
        do {
            try await translator.testConnection()
            return .succeeded
        } catch let error as SubtitleTranslationError {
            let failure = Self.openAICompatibleSettingsError(error)
            if case .openAI(.modelNotFound) = error {
                do {
                    if case .available(let ids) = try await translator.listModels(), !ids.isEmpty {
                        let contextual = FlayerError(category: failure.category, message: FL("找不到这个模型，请从可用模型列表中选择。"),
                                                     detail: failure.detail, recoveries: failure.recoveries)
                        return .failed(contextual, availableModelIDs: ids)
                    }
                } catch is CancellationError {
                    return .failed(Self.flayerError(CancellationError()), availableModelIDs: [])
                } catch {
                    // Keep the chat diagnosis when the optional model lookup fails.
                }
            }
            return .failed(failure, availableModelIDs: [])
        } catch {
            return .failed(Self.flayerError(error), availableModelIDs: [])
        }
    }

    /// Reports the localized outcome to existing callers that only display a connection notice.
    public func testOpenAICompatible(_ configuration: OpenAICompatibleConfiguration, session: URLSession? = nil) async throws {
        if case .failed(let failure, _) = await checkOpenAICompatibleConnection(configuration, session: session) { throw failure }
    }

    /// Saves the key to the Keychain; nil or an empty key removes it. Nothing is written anywhere else.
    public func saveOpenAICompatibleKey(_ key: String?, account: String) throws {
        guard !account.isEmpty, account.count <= 128, !account.contains(where: { $0.isNewline || $0 == "\0" }),
              key.map({ $0.utf8.count <= 8192 && !$0.contains(where: { $0.isNewline || $0 == "\0" }) }) ?? true else {
            throw FlayerError(category: .translationAuth, message: FL("翻译凭证格式无效，请重新输入。"), recoveries: [.openSettings(.translation)])
        }
        do { try credentials.setToken(key?.trimmingCharacters(in: .whitespacesAndNewlines), for: account) }
        catch { throw Self.openAICompatibleSettingsError(error) }
    }
    /// Whether a key is stored, without handing it out.
    public func hasOpenAICompatibleKey(account: String) -> Bool {
        credentials.hasToken(for: account)
    }

    public static var openAICompatibleKeychainDenialMessage: String { FL("钥匙串访问被拒绝，点保存或测试重试") }

    public func openAICompatibleKeyAccessDenied(account: String) -> Bool { credentials.isAccessDenied(for: account) }

    /// Used only for an explicit user retry or connection test.
    public func retryOpenAICompatibleKeyAccess(account: String) { credentials.retryAfterDenial(account: account) }

    private static func openAICompatibleSettingsError(_ error: Error) -> FlayerError {
        if case .keychain(let status)? = error as? SubtitleTranslationError, TranslationCredentialStore.isDenial(status) {
            return .init(category: .translationAuth, message: openAICompatibleKeychainDenialMessage, recoveries: [.openSettings(.translation)])
        }
        return flayerError(error)
    }

    public func saveDeepLXToken(_ token: String?, account: String) throws {
        guard !account.isEmpty, account.count <= 128, !account.contains(where: { $0.isNewline || $0 == "\0" }),
              token.map({ $0.utf8.count <= 8192 && !$0.contains(where: { $0.isNewline || $0 == "\0" }) }) ?? true else {
            throw FlayerError(category: .translationAuth, message: FL("翻译凭证格式无效，请重新输入。"), recoveries: [.openSettings(.translation)])
        }
        if token != nil { DeepLXConfiguration.retryDeferredLegacyMigration(defaults: preferences, credentials: credentials) }
        do { try credentials.setToken(token, for: account) } catch { throw Self.flayerError(error) }
    }

    /// Report presence for this origin without putting its stored token into view state.
    func hasDeepLXToken(endpoint: URL) -> Bool {
        guard let account = DeepLXConfiguration.tokenAccount(for: endpoint) else { return false }
        return credentials.hasToken(for: account)
    }

    public func startTranslation(source: URL, sourceLanguage: String, targetLanguage: String,
                                 engine: FlayerTranslationEngine, mode: FlayerTranslationMode) throws -> UUID {
        try startFileTranslation(source: source, sourceLanguage: sourceLanguage, targetLanguage: targetLanguage, engine: engine, mode: mode)
    }

    /// The staged output is written beside the transcript. The persistent translation cache keeps the user's own setting
    /// and is switched off only while play history is off, because it would leave translated text behind.
    func startTranscriptionTranslation(_ request: TranscriptionTranslationRequest, persistHistory: Bool = true,
                                       recordOutput: (@MainActor (URL) throws -> Void)? = nil,
                                       loadOutput: @escaping OutputLoader) throws -> UUID {
        if let reason = TranscriptionPipelineLanguage.sameLanguageFailure(source: request.sourceLanguage, target: request.targetLanguage) {
            throw FlayerError(category: .unsupportedFormat, message: reason)
        }
        var staged = configuration
        staged.outputDirectory = request.source.deletingLastPathComponent()
        if !persistHistory { staged.persistentCacheEnabled = false }
        let recorder: ResultRecorder? = recordOutput.map { record in { output, _, _, _, _, _ in try record(output) } }
        return try startFileTranslation(source: request.source, sourceLanguage: request.sourceLanguage,
                                        targetLanguage: request.targetLanguage, engine: request.engine, mode: request.mode,
                                        configurationOverride: staged, outputLoaderOverride: loadOutput, resultRecorderOverride: recorder)
    }

    private func startFileTranslation(source: URL, sourceLanguage: String, targetLanguage: String,
                                      engine: FlayerTranslationEngine, mode: FlayerTranslationMode,
                                      configurationOverride: FlayerTranslationConfiguration? = nil,
                                      outputLoaderOverride: OutputLoader? = nil, resultRecorderOverride: ResultRecorder? = nil) throws -> UUID {
        try validate(sourceLanguage: sourceLanguage, targetLanguage: targetLanguage, engine: engine)
        guard source.isFileURL, FileManager.default.fileExists(atPath: source.path) else {
            throw FlayerError(category: .fileNotFound, message: FL("找不到要翻译的本地字幕文件。"), recoveries: [.retry])
        }
        let id = UUID()
        let job = FlayerTranslationJob(id: id, sourceName: source.lastPathComponent, engine: engine, targetLanguage: targetLanguage, mode: mode)
        let generation = registerJob(job)
        launch(id: id, generation: generation, source: source, track: nil, sourceLanguage: sourceLanguage, targetLanguage: targetLanguage, engine: engine, mode: mode,
               configurationOverride: configurationOverride, outputLoaderOverride: outputLoaderOverride, resultRecorderOverride: resultRecorderOverride)
        return id
    }
    public func startTranslation(track: FlayerTrackID, sourceLanguage: String, targetLanguage: String,
                                 engine: FlayerTranslationEngine, mode: FlayerTranslationMode) throws -> UUID {
        try validate(sourceLanguage: sourceLanguage, targetLanguage: targetLanguage, engine: engine)
        guard track.kind == .subtitle, exportTrack != nil else {
            throw FlayerError(category: .unsupportedFormat, message: FL("当前字幕轨不能导出；请选择文本字幕轨或本地字幕文件。"))
        }
        let id = UUID()
        let generation = registerJob(.init(id: id, sourceName: FL("当前字幕轨"), engine: engine, targetLanguage: targetLanguage, mode: mode))
        launch(id: id, generation: generation, source: nil, track: track, sourceLanguage: sourceLanguage, targetLanguage: targetLanguage, engine: engine, mode: mode)
        return id
    }
    public func cancelTranslation(_ id: UUID) {
        guard let index = index(id), Self.isActive(model.translationJobs[index].state) else { return }
        tasks[id]?.cancel()
        model.translationJobs[index].state = .cancelled
    }
    public func cancelAll() { for id in Array(tasks.keys) { cancelTranslation(id) } }

    func cancelWrites(to urls: Set<URL>) async {
        let affected = reservedOutputs.compactMap { url, id in urls.contains(url.resolvingSymlinksInPath()) ? id : nil }
        let running = affected.compactMap { tasks[$0] }
        for id in affected { cancelTranslation(id) }
        for task in running { await task.value }
    }

    private func launch(id: UUID, generation: UInt64, source: URL?, track: FlayerTrackID?, sourceLanguage: String,
                        targetLanguage: String, engine: FlayerTranslationEngine, mode: FlayerTranslationMode,
                        configurationOverride: FlayerTranslationConfiguration? = nil, outputLoaderOverride: OutputLoader? = nil,
                        resultRecorderOverride: ResultRecorder? = nil) {
        let config = configurationOverride ?? configuration
        let cacheDirectory = config.cacheDirectory ?? FlayerSubtitleCaches.application.translations
        let cacheGeneration = config.persistentCacheEnabled ? TranslationCacheStore.generation(directory: cacheDirectory) : nil
        let expectedMedia = mediaIdentity()
        let exporter = exportTrack
        let stagedSources = retainStagedSources?() ?? []
        tasks[id] = Task { [weak self] in
            guard let self else { return }
            var reservedOutput: URL?
            defer {
                withExtendedLifetime(stagedSources) {}
                self.tasks[id] = nil
                if let reservedOutput { self.reservedOutputs[reservedOutput] = nil }
            }
            do {
                try Task.checkCancellation()
                let input: URL
                if let source { input = source }
                else if let track, let exporter {
                    guard currentGeneration == generation, mediaIdentity() == expectedMedia else { throw CancellationError() }
                    input = try await exporter(track)
                }
                else { throw FlayerError(category: .unsupportedFormat, message: FL("字幕轨导出尚未连接到播放内核。")) }
                try Task.checkCancellation()
                let translator = try await makeTranslator(engine: engine, source: sourceLanguage, target: targetLanguage,
                                                          configuration: config, cacheDirectory: cacheDirectory, cacheGeneration: cacheGeneration)
                try Task.checkCancellation()
                guard FileManager.default.fileExists(atPath: input.path) else {
                    throw FlayerError(category: .fileNotFound, message: FL("找不到要翻译的本地字幕文件。"), recoveries: [.retry])
                }
                let output = try outputURL(for: input, target: targetLanguage, mode: mode, configuration: config, embedded: track != nil)
                reservedOutput = output
                reservedOutputs[output] = id
                update(id) { $0.sourceName = input.lastPathComponent; $0.state = .running }
                let result = try await SubtitleTranslationService.translateFile(source: input, destination: output,
                    sourceLanguage: sourceLanguage, targetLanguage: targetLanguage,
                    mode: mode == .bilingual ? .bilingual : .translatedOnly, options: config.layout,
                    using: translator, progress: { [weak self] progress in
                        Task { @MainActor in self?.recordProgress(id, progress) }
                    })
                try Task.checkCancellation()
                let staging = stagedSources.first { $0.folder == input.deletingLastPathComponent() }
                do { try (resultRecorderOverride ?? recordOutput)?(output, input, targetLanguage, engine, generation, staging?.folder) }
                catch {
                    try? FileManager.default.removeItem(at: output)
                    throw error
                }
                var warnings = result.warnings
                if currentGeneration != generation || mediaIdentity() != expectedMedia {
                    warnings.append(FL("播放媒体已切换，译文已保存，未自动替换当前字幕。"))
                } else if let loader = outputLoaderOverride ?? loadOutput {
                    do { try await loader(output) }
                    catch { warnings.append(FL("译文已保存，但自动加载失败；请从字幕列表手动打开生成文件。")) }
                } else { warnings.append(FL("译文已保存，播放器自动加载接口尚未连接。")) }
                try Task.checkCancellation()
                update(id) {
                    $0.completedSegments = result.translatedSegmentCount
                    $0.totalSegments = max($0.totalSegments, result.translatedSegmentCount)
                    $0.skippedCues = result.skippedCueCount
                    $0.warnings = warnings
                    $0.state = .finished(outputURL: output)
                }
            } catch is CancellationError { update(id, allowTerminal: true) { $0.state = .cancelled } }
            catch { update(id) { $0.state = .failed(Self.flayerError(error)) } }
        }
    }

    private func makeTranslator(engine: FlayerTranslationEngine, source: String, target: String,
                                configuration: FlayerTranslationConfiguration, cacheDirectory: URL,
                                cacheGeneration: UInt64?) async throws -> any SubtitleTextTranslating {
        let translator: any SubtitleTextTranslating
        if let factory = translatorFactory { translator = try await factory(engine, source, target) }
        else {
            switch engine {
            case .deepLX:
                guard let endpoint = configuration.deepLXEndpoint else { throw SubtitleTranslationError.invalidEndpoint }
                translator = try DeepLXSubtitleTranslator(configuration: .init(endpoint: endpoint, tokenAccount: configuration.deepLXTokenAccount), credentials: credentials)
            case .openAICompatible:
                translator = OpenAICompatibleSubtitleTranslator(configuration: try resolvedOpenAICompatible(configuration: configuration), credentials: credentials)
            case .apple:
                if let installed = appleSessions[Self.languagePair(source, target)] { translator = installed }
                else {
                    #if canImport(Translation)
                    if #available(macOS 26.0, *) { translator = try AppleSubtitleTranslator(installedSource: source, targetLanguage: target) }
                    else { throw SubtitleTranslationError.appleUnavailable }
                    #else
                    throw SubtitleTranslationError.appleUnavailable
                    #endif
                }
            }
        }
        var cache: TranslationCacheStore?
        if let cacheGeneration, cacheGeneration == TranslationCacheStore.generation(directory: cacheDirectory),
           let key = try? TranslationCacheStore.key(credentials: credentials) {
            cache = try? TranslationCacheStore(directory: cacheDirectory, encryptionKey: key, jobGeneration: cacheGeneration)
        }
        var identity = engine.rawValue + (configuration.deepLXEndpoint?.absoluteString ?? "")
        if engine == .openAICompatible, let service = try? resolvedOpenAICompatible(configuration: configuration) {
            // A different address or model is a different translator: its answers are not reused.
            identity += service.baseURL.absoluteString + "|" + service.model
        }
        return try CachedGlossarySubtitleTranslator(underlying: translator, cache: cache, engineIdentity: identity, glossary: configuration.glossary)
    }
    private func outputURL(for source: URL, target: String, mode: FlayerTranslationMode,
                           configuration: FlayerTranslationConfiguration, embedded: Bool) throws -> URL {
        let folder = configuration.outputDirectory ?? (embedded ? FlayerTranscriptCache.defaultTranslationDirectory : source.deletingLastPathComponent())
        guard folder.isFileURL else { throw SubtitleTranslationError.invalidDestination }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let suffix = mode == .bilingual ? "双语" : "译文"  // l10n-ignore
        let stem = source.deletingPathExtension().lastPathComponent + "." + target + "." + suffix
        for number in 1...1000 {
            let name = stem + (number == 1 ? "" : ".\(number)") + "." + source.pathExtension.lowercased()
            let result = folder.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: result.path), reservedOutputs[result] == nil { return result }
        }
        throw SubtitleTranslationError.outputExists
    }
    private func validate(sourceLanguage: String, targetLanguage: String, engine: FlayerTranslationEngine) throws {
        guard Self.validLanguage(sourceLanguage), Self.validLanguage(targetLanguage), targetLanguage.lowercased() != "auto" else {
            throw FlayerError(category: .translationInvalidResponse, message: FL("请选择有效的源语言和目标语言。"), recoveries: [.openSettings(.translation)])
        }
        if engine == .apple, sourceLanguage.lowercased() == "auto" { throw Self.flayerError(SubtitleTranslationError.sourceLanguageRequired) }
        // The model detects the source language when it is "auto". The address and the model name must be usable before a job starts.
        if engine == .openAICompatible, translatorFactory == nil {
            do { _ = try resolvedOpenAICompatible(configuration: configuration) } catch { throw Self.flayerError(error) }
        }
    }
    private func recordProgress(_ id: UUID, _ progress: SubtitleTranslationProgress) {
        update(id) {
            $0.completedSegments = max($0.completedSegments, progress.completedSegments)
            $0.totalSegments = max($0.totalSegments, progress.totalSegments)
        }
    }
    private func index(_ id: UUID) -> Int? { model.translationJobs.firstIndex { $0.id == id } }
    private func update(_ id: UUID, allowTerminal: Bool = false, _ body: (inout FlayerTranslationJob) -> Void) {
        guard let index = index(id), allowTerminal || Self.isActive(model.translationJobs[index].state) else { return }
        body(&model.translationJobs[index])
    }
    private static func isActive(_ state: FlayerTranslationJob.State) -> Bool {
        switch state { case .preparing, .running: return true; default: return false }
    }
    private static func validLanguage(_ value: String) -> Bool {
        value.count <= 32 && value.range(of: #"^[A-Za-z]{2,8}(?:[-_][A-Za-z0-9]{1,8})*$"#, options: .regularExpression) != nil
    }
    private static func languagePair(_ source: String, _ target: String) -> String { source.lowercased() + ">" + target.lowercased() }

    public static func flayerError(_ error: Error) -> FlayerError {
        if let error = error as? FlayerError { return error }
        if error is CancellationError { return .init(category: .cancelled, message: FL("字幕翻译已取消。")) }
        if let error = error as? SubtitleTranslationError {
            switch error {
            case .http(let code) where [401, 403].contains(code): return .init(category: .translationAuth, message: FL("翻译凭证无效或无权限，请检查 Token。"), detail: "HTTP \(code)", recoveries: [.openSettings(.translation)])
            case .http(429): return .init(category: .translationRateLimited, message: FL("翻译服务请求过多，请稍后重试。"), recoveries: [.retry])
            case .http(let code): return .init(category: .network, message: FL("翻译服务暂不可用，请稍后重试。"), detail: "HTTP \(code)", recoveries: [.retry])
            case .appleUnavailable: return .init(category: .translationEngineUnavailable, message: FL("当前系统不能后台翻译，请由系统翻译面板提供会话或选择 DeepLX。"), recoveries: [.openSettings(.translation)])
            case .appleModelsNotInstalled: return .init(category: .translationModelMissing, message: FL("尚未安装所需语言模型，请在系统翻译面板下载后重试。"), recoveries: [.openSettings(.translation)])
            case .sourceLanguageRequired: return .init(category: .translationModelMissing, message: FL("Apple 翻译需要明确指定源语言。"), recoveries: [.openSettings(.translation)])
            case .invalidEndpoint: return .init(category: .translationEngineUnavailable, message: FL("请配置有效的 DeepLX HTTPS 地址；本机服务可使用 HTTP。"), recoveries: [.openSettings(.translation)])
            case .openAI(let failure):
                let category: FlayerError.Category
                var recoveries: [FlayerRecovery] = [.openSettings(.translation)]
                switch failure {
                case .rateLimited: category = .translationRateLimited; recoveries = [.retry]
                case .unreachable: category = .network; recoveries = [.retry, .openSettings(.translation)]
                case .unrecognized: category = .translationInvalidResponse; recoveries = [.retry]
                case .modelNotFound: category = .translationModelMissing
                case .authentication, .insufficientQuota: category = .translationAuth
                case .invalidAddress, .missingModel: category = .translationEngineUnavailable
                }
                return .init(category: category, message: failure.humanMessage, detail: failure.detail, recoveries: recoveries)
            case .keychain: return .init(category: .translationAuth, message: FL("无法访问翻译凭证，请重新保存 Token。"), recoveries: [.openSettings(.translation)])
            case .unsupportedFormat: return .init(category: .unsupportedFormat, message: FL("当前字幕格式不能保留样式翻译，请选择 ASS、SSA、SRT 或 WebVTT 文本字幕。"))
            case .outputExists: return .init(category: .permissionDenied, message: FL("字幕目标文件已经存在，请选择其它名称。"))
            case .invalidDestination: return .init(category: .permissionDenied, message: FL("无法写入字幕目标文件夹。"))
            default: return .init(category: .translationInvalidResponse, message: FL("字幕结构或翻译结果无效，原字幕文件未被改写。"), recoveries: [.retry])
            }
        }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            return .init(category: ns.code == NSURLErrorTimedOut ? .timeout : .network,
                         message: ns.code == NSURLErrorTimedOut ? FL("翻译请求超时，请重试。") : FL("翻译网络请求失败，请检查连接。"), recoveries: [.retry])
        }
        return .init(category: .translationInvalidResponse, message: FL("字幕翻译未完成，原字幕文件未被改写。"), recoveries: [.retry])
    }
}
