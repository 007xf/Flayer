import Foundation

@MainActor
final class FlayerTranscriptCache {
    static let shared = FlayerTranscriptCache(directory: defaultDirectory, translationDirectory: defaultTranslationDirectory, writesLegacyCache: {
        FlayerPreferencesStore.shared.value.persistHistory
    })

    private static var defaultDirectory: URL {
        if let root = FlayerUITestEnvironment.rootURL {
            return root.appendingPathComponent("05 面板缓存/Transcripts", isDirectory: true)  // l10n-ignore
        }
        return FlayerStorageLocations.caches.appendingPathComponent("Transcripts", isDirectory: true)
    }

    static var defaultTranslationDirectory: URL {
        if let root = FlayerUITestEnvironment.rootURL {
            return root.appendingPathComponent("05 面板缓存/TranslatedSubtitles", isDirectory: true)  // l10n-ignore
        }
        return FlayerStorageLocations.applicationSupport.appendingPathComponent("TranslatedSubtitles", isDirectory: true)
    }

    private let directory: URL
    private let translationDirectory: URL?
    private let legacyFiles = TranscriptionScratchFiles()
    private let writesLegacyCache: @MainActor () -> Bool
    private(set) var generation = UUID()
    private var deletionRevision: UInt64 = 0
    private var deletionInProgress = false
    private var deletingPaths: Set<URL> = []
    private var cascadingTranscriptPaths: Set<URL> = []
    private var writers: [URL: Writer] = [:]

    private final class Writer {
        weak var job: PlaybackTranscriptionJob?
        init(_ job: PlaybackTranscriptionJob) { self.job = job }
    }

    init(directory: URL, translationDirectory: URL? = nil, writesLegacyCache: @escaping @MainActor () -> Bool = { true }) {
        self.directory = directory
        self.translationDirectory = translationDirectory
        self.writesLegacyCache = writesLegacyCache
    }

    func write(_ transcript: String, name: String, generation: UUID) throws -> URL {
        guard generation == self.generation else { throw CancellationError() }
        // Translation writes beside its source. Each generation has its own folder so that new
        // transcriptions cannot recreate a directory an older translation was writing to.
        try Task.checkCancellation()
        let root = writesLegacyCache() ? directory : legacyFiles.folder
        let folder = root.appendingPathComponent(generation.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = folder.appendingPathComponent(name)
        try transcript.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    func clear() {
        generation = UUID()
        legacyFiles.discard()
        try? FileManager.default.removeItem(at: directory)
    }
}

/// What a stored transcript was made with. Older variants keep their original keys so reopening can still attach them.
struct TranscriptVariant: Codable, Equatable, Sendable {
    enum Engine: String, Codable, Sendable { case apple, whisper }
    static let whisperTimingVersion = WhisperCLITranscriber.dtwQuality == nil ? 2 : 3

    let engine: Engine
    let modelDigest: String?
    let language: String
    let targetLanguage: String?
    let mode: FlayerTranslationMode?
    let translationEngine: FlayerTranslationEngine?
    let timingVersion: Int?
    let quality: TranscriptionQuality?
    let vadEnabled: Bool?
    let promptDigest: String?

    init(engine: Engine, model: URL? = nil, options: TranscriptionPipelineOptions, vadEnabled: Bool = false) {
        self.init(engine: engine, model: model, options: options, vadEnabled: vadEnabled,
                  timingVersion: engine == .whisper ? Self.whisperTimingVersion : 1)
    }

    init(engine: Engine, model: URL? = nil, options: TranscriptionPipelineOptions, vadEnabled: Bool = false, timingVersion: Int?) {
        self.engine = engine
        modelDigest = model.map { url in
            let location = timingVersion == nil ? url.lastPathComponent : url.standardizedFileURL.path
            return transcriptDigest(Data(location.utf8))
        }
        language = options.spokenLanguage
        targetLanguage = options.translates ? options.targetLanguage : nil
        mode = options.translates ? options.mode : nil
        translationEngine = options.translates ? options.engine : nil
        self.timingVersion = timingVersion
        let recordsWhisperSettings = engine == .whisper && (timingVersion ?? 0) >= 2
        quality = recordsWhisperSettings ? options.quality : nil
        self.vadEnabled = recordsWhisperSettings ? vadEnabled : nil
        promptDigest = recordsWhisperSettings ? options.promptDigest : nil
    }

    var key: String {
        var parts = [engine.rawValue, modelDigest ?? "", language, targetLanguage ?? "",
                     mode?.rawValue ?? "", translationEngine?.rawValue ?? ""]
        if let timingVersion { parts.append(String(timingVersion)) }
        if let quality, let vadEnabled {
            parts += [quality.rawValue, vadEnabled ? "vad" : "no-vad", promptDigest ?? ""]
        }
        return transcriptDigest(parts: parts)
    }
}

struct CachedTranscript: Equatable, Sendable {
    struct Manifest: Codable, Equatable, Sendable {
        let identity: TranscriptIdentity
        let variant: TranscriptVariant
        let revision: UUID
        let createdAt: Date
        let lineCount: Int
        let detectedLanguage: String?
        var translatedLineCount: Int?
        var transcriptDeleted: Bool? = nil
    }

    let manifest: Manifest
    let transcript: URL
    let translation: URL?
    var subtitle: URL { translation ?? transcript }
}

extension FlayerTranscriptCache {
    func hasIndex() async -> Bool {
        let folder = directory.appendingPathComponent("v1", isDirectory: true)
        return await Task.detached(priority: .utility) { FileManager.default.fileExists(atPath: folder.path) }.value
    }

    /// Capturing the root and generation on the main actor lets opens perform the disk read off it.
    func lookup(_ identity: TranscriptIdentity, variant: TranscriptVariant? = nil) async -> CachedTranscript? {
        let root = directory, expected = generation, revision = deletionRevision
        guard !deletionInProgress else { return nil }
        let result = await Task.detached(priority: .utility) {
            Self.read(root: root, identity: identity, variant: variant)
        }.value
        return generation == expected && deletionRevision == revision && !Task.isCancelled ? result : nil
    }

    static func shouldAutoReuse(history: Bool, preference: Bool, hasEntry: Bool) -> Bool {
        history && preference && hasEntry
    }

    @discardableResult
    func publish(identity: TranscriptIdentity, variant: TranscriptVariant, transcript: URL, translation: URL?,
                 lineCount: Int, detectedLanguage: String?, translatedLineCount: Int?, generation: UUID,
                 now: Date = Date()) throws -> CachedTranscript {
        try Task.checkCancellation()
        guard generation == self.generation else { throw CancellationError() }
        let folder = Self.index(in: directory, for: identity)
        let manifest = CachedTranscript.Manifest(identity: identity, variant: variant, revision: UUID(), createdAt: now,
                                                 lineCount: lineCount, detectedLanguage: detectedLanguage,
                                                 translatedLineCount: translation.map { _ in translatedLineCount ?? 0 })
        let entry = Self.entry(for: manifest, in: folder)
        let revision = entry.transcript.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: revision, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try FileManager.default.copyItem(at: transcript, to: entry.transcript)
            let spoken = AIResultRecord.recognizedLanguage(variant.language) ?? detectedLanguage
            var rawRecord = AIResultSidecar.read(transcript) ?? .transcript(language: spoken, engine: variant.engine,
                modelName: nil, identity: identity, now: now)
            rawRecord.cacheCopy = true
            try AIResultSidecar.write(rawRecord, nextTo: entry.transcript)
            if let translation, let output = entry.translation {
                try FileManager.default.copyItem(at: translation, to: output)
                var translatedRecord = AIResultSidecar.read(translation) ?? .translation(language: variant.targetLanguage,
                    engine: variant.translationEngine, transcript: rawRecord, now: now)
                translatedRecord.cacheCopy = true
                try AIResultSidecar.write(translatedRecord, nextTo: output)
            }
            try Task.checkCancellation()
            // A single atomic manifest replacement publishes both artifacts together.
            let data = try JSONEncoder().encode(manifest)
            try data.write(to: folder.appendingPathComponent(variant.key + ".json"), options: .atomic)
            return entry
        } catch {
            try? FileManager.default.removeItem(at: revision)
            throw error
        }
    }

    private nonisolated static func index(in root: URL, for identity: TranscriptIdentity) -> URL {
        root.appendingPathComponent("v1", isDirectory: true).appendingPathComponent(identity.digest, isDirectory: true)
    }

    private nonisolated static func entry(for manifest: CachedTranscript.Manifest, in folder: URL) -> CachedTranscript {
        let revision = folder.appendingPathComponent(manifest.revision.uuidString, isDirectory: true)
        return CachedTranscript(manifest: manifest, transcript: revision.appendingPathComponent("transcript.srt"),
                                translation: manifest.translatedLineCount.map { _ in revision.appendingPathComponent("translation.srt") })
    }

    private nonisolated static func read(root: URL, identity: TranscriptIdentity, variant: TranscriptVariant?) -> CachedTranscript? {
        let folder = index(in: root, for: identity)
        let candidates: [URL]
        if let variant { candidates = [folder.appendingPathComponent(variant.key + ".json")] }
        else {
            // Spell each entry from `folder` so both lookup modes return identical URLs for one revision.
            candidates = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).map { folder.appendingPathComponent($0) }
        }
        return candidates.compactMap { candidate -> CachedTranscript? in
            guard ManagedAISubtitleFile(url: candidate, root: root) != nil,
                  let entry = readEntry(at: candidate, identity: identity),
                  variant.map({ $0 == entry.manifest.variant }) ?? true,
                  variant?.targetLanguage == nil || entry.translation != nil else { return nil }
            guard entry.manifest.transcriptDeleted == true ? entry.translation != nil :
                  ManagedAISubtitleFile(url: entry.transcript, root: root) != nil else { return nil }
            if let translation = entry.translation, ManagedAISubtitleFile(url: translation, root: root) == nil { return nil }
            return entry
        }.max {
            if ($0.translation != nil) != ($1.translation != nil) { return $0.translation == nil }
            if $0.manifest.createdAt != $1.manifest.createdAt { return $0.manifest.createdAt < $1.manifest.createdAt }
            return $0.manifest.variant.key < $1.manifest.variant.key
        }
    }

    private nonisolated static func readEntry(at url: URL, identity: TranscriptIdentity) -> CachedTranscript? {
        guard url.pathExtension == "json",
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true, values.isSymbolicLink != true, (values.fileSize ?? 0) <= 16_384,
              let data = try? Data(contentsOf: url),
              let manifest = try? JSONDecoder().decode(CachedTranscript.Manifest.self, from: data),
              manifest.identity == identity, url.deletingPathExtension().lastPathComponent == manifest.variant.key else { return nil }
        return entry(for: manifest, in: url.deletingLastPathComponent())
    }
}

extension FlayerTranscriptCache {
    func registerWriter(in folder: URL, job: PlaybackTranscriptionJob) {
        writers = writers.filter { $0.value.job != nil }
        writers[folder] = Writer(job)
    }

    func recordTranslation(at url: URL, source: URL, language: String, engine: FlayerTranslationEngine,
                           stagingFolder: URL? = nil, now: Date = Date()) throws -> AIResultRecord {
        if !cascadingTranscriptPaths.isEmpty, cascadingTranscriptPaths.contains(source.resolvingSymlinksInPath()) {
            throw CancellationError()
        }
        let folders = [stagingFolder].compactMap { $0 }
        let transcript = managedFile(source, stagingFolders: folders).flatMap { AIResultSidecar.read($0.url) }
        let record = AIResultRecord.translation(language: language, engine: engine, transcript: transcript, now: now)
        if managedFile(url, stagingFolders: folders) != nil {
            try AIResultSidecar.write(record, nextTo: url)
        }
        return record
    }

    func result(at url: URL, languageHint: String? = nil, stagingFolders: [URL] = []) -> AISubtitleTrackResult? {
        guard let file = managedFile(url, stagingFolders: stagingFolders) else { return nil }
        let sidecar = AIResultSidecar.read(file.url)
        guard let record = sidecar ?? legacyRecord(for: file, languageHint: languageHint) else { return nil }
        let fromCache = sidecar.map { $0.cacheCopy == true } ?? isIndexed(file)
        return .init(record: record, fileName: url.lastPathComponent, fromCache: fromCache, canDelete: true)
    }

    func isDeleting(_ url: URL) -> Bool {
        !deletingPaths.isEmpty && deletingPaths.contains(url.resolvingSymlinksInPath())
    }

    /// Deletes one logical artifact, including its staged and published copies. The player callback runs
    /// while the files still exist. Cache lookups overlapping the deletion cannot return a stale snapshot.
    func deleteResult(at url: URL, includingTranslations: Bool = false, stagingFolders: [URL] = [],
                      unload: @MainActor (Set<URL>) async throws -> Void) async throws {
        guard let file = managedFile(url, stagingFolders: stagingFolders) else {
            throw AISubtitleDeletionError.outsideManagedFolders
        }
        guard !deletionInProgress else { throw AISubtitleDeletionError.deletionInProgress }
        guard let selected = AIResultSidecar.read(file.url) ?? legacyRecord(for: file, languageHint: nil) else {
            throw AISubtitleDeletionError.notAIResult
        }
        deletionInProgress = true
        deletionRevision &+= 1
        defer { deletionInProgress = false; deletingPaths = []; cascadingTranscriptPaths = [] }

        let indexIdentity = selected.identity ?? indexedIdentity(file)
        let folders = stagingFolders + Array(writers.keys) + [legacyFiles.folder] + [translationDirectory].compactMap { $0 }
        let manifests = indexIdentity.map(indexEntries) ?? [:]
        let cachedFolders = indexIdentity.flatMap(validatedIndexFolder).map(contents) ?? []
        let candidates = folders.flatMap(contents) + cachedFolders.flatMap(contents)
        let knownRecord = AIResultSidecar.read(file.url)
        var targets = [file.url: file]
        for candidate in candidates {
            guard let target = managedFile(candidate, stagingFolders: folders), let record = AIResultSidecar.read(target.url),
                  let knownRecord else { continue }
            if record.id == knownRecord.id || (includingTranslations && knownRecord.kind == .transcript && record.transcriptID == knownRecord.id) {
                targets[target.url] = target
            }
        }
        if includingTranslations, selected.kind == .transcript {
            for entry in manifests.values {
                if targets[entry.transcript.resolvingSymlinksInPath()] != nil, let translation = entry.translation,
                   let target = managedFile(translation, stagingFolders: []) {
                    targets[target.url] = target
                }
            }
        }
        let urls = Set(targets.keys)
        deletingPaths = urls
        if includingTranslations && selected.kind == .transcript { cascadingTranscriptPaths = urls }
        let affectedWriters = writers.compactMap { folder, writer in
            let canonical = folder.resolvingSymlinksInPath().pathComponents
            return urls.contains(where: { $0.pathComponents.starts(with: canonical) }) ? writer.job : nil
        }
        for writer in affectedWriters { await writer.cancelForDeletion() }
        try await unload(urls)

        // A writer may have created a new revision while the player was unloading a track. Re-read
        // manifests before changing the index so an unrelated replacement is never overwritten.
        let current = indexIdentity.map(indexEntries) ?? [:]
        // Decide which manifests are affected while the files still exist: resolving the path of a file that is
        // already gone can spell a system folder differently (/var against /private/var) and miss the match.
        let affected = current.map { manifestURL, entry in
            (manifestURL, entry,
             urls.contains(entry.transcript.resolvingSymlinksInPath()),
             entry.translation.map { urls.contains($0.resolvingSymlinksInPath()) } ?? false)
        }
        do {
            for target in targets.values { try target.unlinkSubtitleAndRecord() }
            for (manifestURL, entry, rawDeleted, translationDeleted) in affected {
                guard rawDeleted || translationDeleted else { continue }
                var manifest = entry.manifest
                if rawDeleted { manifest.transcriptDeleted = true }
                if translationDeleted { manifest.translatedLineCount = nil }
                guard let file = ManagedAISubtitleFile(url: manifestURL, root: directory) else { continue }
                if manifest.transcriptDeleted == true && manifest.translatedLineCount == nil {
                    try file.unlinkManifest()
                } else {
                    try file.replaceManifest(with: JSONEncoder().encode(manifest))
                }
            }
            for writer in affectedWriters { writer.forgetDeletedResults(urls) }
        } catch {
            throw AISubtitleDeletionError.couldNotDelete
        }
    }

    private func managedFile(_ url: URL, stagingFolders: [URL]) -> ManagedAISubtitleFile? {
        guard SubtitleFormat(fileExtension: url.pathExtension) != nil else { return nil }
        for folder in [directory, legacyFiles.folder] + [translationDirectory].compactMap({ $0 }) + stagingFolders {
            if let file = ManagedAISubtitleFile(url: url, root: folder) { return file }
        }
        return nil
    }

    private func isIndexed(_ file: ManagedAISubtitleFile) -> Bool {
        file.root.path == directory.resolvingSymlinksInPath().path && file.components.first == "v1"
    }

    private func indexedIdentity(_ file: ManagedAISubtitleFile) -> TranscriptIdentity? {
        guard isIndexed(file), file.components.count == 4 else { return nil }
        return TranscriptIdentity(digest: file.components[1])
    }

    private func legacyRecord(for file: ManagedAISubtitleFile, languageHint: String?) -> AIResultRecord? {
        if let identity = indexedIdentity(file) {
            for entry in indexEntries(identity).values {
                if entry.transcript.resolvingSymlinksInPath() == file.url {
                    let language = AIResultRecord.recognizedLanguage(entry.manifest.variant.language) ?? entry.manifest.detectedLanguage
                    return .init(id: entry.manifest.revision, kind: .transcript, language: language)
                }
                if entry.translation?.resolvingSymlinksInPath() == file.url {
                    return .init(id: entry.manifest.revision, kind: .translation,
                                 language: AIResultRecord.recognizedLanguage(entry.manifest.variant.targetLanguage))
                }
            }
            return nil
        }
        let kind: AIResultRecord.Kind
        if file.root.path == translationDirectory?.resolvingSymlinksInPath().path { kind = .translation }
        else if file.root.path == directory.resolvingSymlinksInPath().path || file.root.path == legacyFiles.folder.resolvingSymlinksInPath().path {
            kind = .transcript
        } else { return nil }
        // Legacy unindexed output has no language record. The player may have a language tag.
        let legacyID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
        return .init(id: legacyID, kind: kind, language: AIResultRecord.recognizedLanguage(languageHint))
    }

    private func indexEntries(_ identity: TranscriptIdentity) -> [URL: CachedTranscript] {
        guard let folder = validatedIndexFolder(identity) else { return [:] }
        return Dictionary(uniqueKeysWithValues: contents(folder).compactMap { url in
            Self.readEntry(at: url, identity: identity).map { (url, $0) }
        })
    }

    private func validatedIndexFolder(_ identity: TranscriptIdentity) -> URL? {
        guard identity.digest.utf8.count == 64,
              identity.digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        let folder = Self.index(in: directory, for: identity)
        let expected = directory.resolvingSymlinksInPath().pathComponents + ["v1", identity.digest]
        return folder.resolvingSymlinksInPath().pathComponents == expected ? folder : nil
    }

    private func contents(_ folder: URL) -> [URL] {
        guard let values = try? folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              values.isDirectory == true, values.isSymbolicLink != true else { return [] }
        return (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
    }
}
