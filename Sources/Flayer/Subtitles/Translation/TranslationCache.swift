import Foundation
import CryptoKit
import os
import Darwin

/// On-disk entries contain only AES-GCM sealed translations. Source sentences
/// exist only as SHA-256 lookup keys; the encryption key is held in Keychain.
public actor TranslationCacheStore {
    private struct Entry: Codable { let created: Date; let sealed: Data }
    private static let clearGenerations = OSAllocatedUnfairLock(initialState: [URL: UInt64]())
    public let directory: URL
    private let encryptionKey: SymmetricKey
    private let maximumAge: TimeInterval
    private let maximumEntries: Int
    private let jobGeneration: UInt64?
    private var writes = 0

    public init(directory: URL, encryptionKey: Data, maximumAge: TimeInterval = 30 * 86400,
                maximumEntries: Int = 10000) throws {
        try self.init(directory: directory, encryptionKey: encryptionKey, maximumAge: maximumAge,
                      maximumEntries: maximumEntries, jobGeneration: nil)
    }

    init(directory: URL, encryptionKey: Data, maximumAge: TimeInterval = 30 * 86400,
         maximumEntries: Int = 10000, jobGeneration: UInt64?) throws {
        guard directory.isFileURL, encryptionKey.count == 32 else { throw SubtitleTranslationError.invalidDestination }
        self.directory = Self.canonical(directory)
        self.encryptionKey = SymmetricKey(data: encryptionKey)
        self.maximumAge = max(0, maximumAge)
        self.maximumEntries = max(1, min(50000, maximumEntries))
        self.jobGeneration = jobGeneration
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
    }

    public static func key(credentials: any TranslationCredentialStoring,
                           account: String = "translation-cache.aes256.v1") throws -> Data {
        if let stored = try credentials.token(for: account), let key = Data(base64Encoded: stored), key.count == 32 { return key }
        let key = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        try credentials.setToken(key.base64EncodedString(), for: account)
        return key
    }

    public static func digest(engine: String, sourceLanguage: String, targetLanguage: String,
                              text: String, glossary: [SubtitleGlossaryEntry]) -> String {
        let glossaryID = glossary.map { $0.source + "\u{1F}" + $0.target }.joined(separator: "\u{1E}")
        let input = ["flayer.translation.v1", engine, sourceLanguage.lowercased(), targetLanguage.lowercased(), glossaryID, text]
            .joined(separator: "\u{0}")
        return SHA256.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    public func value(for key: String) -> String? {
        guard Self.validKey(key), jobGeneration.map({ $0 == Self.generation(directory: directory) }) ?? true else { return nil }
        let url = file(key)
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= 256 * 1024,
              let data = try? Data(contentsOf: url), let entry = try? JSONDecoder().decode(Entry.self, from: data),
              Date().timeIntervalSince(entry.created) <= maximumAge,
              let box = try? AES.GCM.SealedBox(combined: entry.sealed),
              let clear = try? AES.GCM.open(box, using: encryptionKey, authenticating: Data(key.utf8)),
              let text = String(data: clear, encoding: .utf8), !text.isEmpty else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return text
    }
    public func put(_ text: String, for key: String) throws {
        guard Self.validKey(key), !text.isEmpty, text.utf8.count <= 128 * 1024 else { throw SubtitleTranslationError.invalidTranslation }
        let initialGeneration = jobGeneration ?? Self.generation(directory: directory)
        let sealed = try AES.GCM.seal(Data(text.utf8), using: encryptionKey, authenticating: Data(key.utf8))
        guard let combined = sealed.combined else { throw SubtitleTranslationError.invalidResponse }
        let url = file(key)
        let data = try JSONEncoder().encode(Entry(created: Date(), sealed: combined))
        let directory = self.directory
        let staged = directory.appendingPathComponent(Self.stagePrefix + UUID().uuidString)
        guard FileManager.default.createFile(atPath: staged.path, contents: nil, attributes: [.posixPermissions: 0o600])
        else { throw SubtitleTranslationError.invalidDestination }
        defer { try? FileManager.default.removeItem(at: staged) }
        let output = try FileHandle(forWritingTo: staged)
        do { try output.write(contentsOf: data); try output.close() }
        catch { try? output.close(); throw error }
        // Only the atomic rename and the generation check share the clear lock.
        try Self.clearGenerations.withLock { generations in
            guard initialGeneration == generations[directory, default: 0] else { throw CancellationError() }
            guard rename(staged.path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        writes += 1
        if writes == 1 || writes % 64 == 0 { try prune() }
    }
    public func clear() throws {
        try Self.clear(directory: directory)
    }

    static func generation(directory: URL) -> UInt64 {
        let directory = canonical(directory)
        return clearGenerations.withLock { $0[directory, default: 0] }
    }

    /// The key of a folder in the generation table. Symlinks (`/var` -> `/private/var`) are resolved on the nearest
    /// existing ancestor, so the key is the same before and after the folder is created.
    static func canonical(_ url: URL) -> URL {
        let manager = FileManager.default
        var existing = url.standardizedFileURL
        var tail: [String] = []
        while existing.path != "/", !manager.fileExists(atPath: existing.path) {
            tail.insert(existing.lastPathComponent, at: 0)
            existing = existing.deletingLastPathComponent()
        }
        var resolved = existing.resolvingSymlinksInPath()
        for component in tail { resolved.appendPathComponent(component, isDirectory: true) }
        return resolved
    }

    /// Removes the tombstone folder. The default runs on a background queue so that clearing never waits for
    /// thousands of unlinks (the caller may be the main actor). Tests replace it to observe the tombstone.
    nonisolated(unsafe) static var tombstoneRemover: @Sendable (URL) -> Void = { url in
        DispatchQueue.global(qos: .utility).async { removeTombstones(for: url) }
    }
    private static let stagePrefix = ".flayer-translation-stage-"
    private static func isStage(_ name: String) -> Bool {
        name.hasPrefix(stagePrefix) && UUID(uuidString: String(name.dropFirst(stagePrefix.count))) != nil
    }
    private static let tombstoneMarker = ".retired-"

    /// Deletes `tombstone` and any older tombstone of the same folder left behind by a quit in the middle.
    static func removeTombstones(for tombstone: URL) {
        let manager = FileManager.default
        try? manager.removeItem(at: tombstone)
        let parent = tombstone.deletingLastPathComponent()
        let prefix = tombstone.lastPathComponent.components(separatedBy: tombstoneMarker).first.map { $0 + tombstoneMarker } ?? ""
        guard !prefix.isEmpty, let siblings = try? manager.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil) else { return }
        for url in siblings where url.lastPathComponent.hasPrefix(prefix) { try? manager.removeItem(at: url) }
    }

    /// Clearing needs neither a cache instance nor access to the encryption key. The folder is dedicated to the
    /// cache: under the lock it is renamed to a tombstone and made again (two metadata operations, whatever the
    /// number of entries). Names that are not cache entries are moved back (a name listing, no unlinks) and the
    /// tombstone is deleted in the background. Writes that began before the clear are refused by the generation,
    /// which is bumped in the same critical section.
    static func clear(directory: URL) throws {
        guard directory.isFileURL else { throw SubtitleTranslationError.invalidDestination }
        let directory = canonical(directory)
        let tombstone: URL? = try clearGenerations.withLock { generations in
            generations[directory, default: 0] &+= 1
            let manager = FileManager.default
            guard manager.fileExists(atPath: directory.path) else { return nil }
            let tombstone = directory.deletingLastPathComponent()
                .appendingPathComponent(directory.lastPathComponent + tombstoneMarker + UUID().uuidString, isDirectory: true)
            try manager.moveItem(at: directory, to: tombstone)
            try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            return tombstone
        }
        guard let tombstone else { return }
        let manager = FileManager.default
        for url in (try? manager.contentsOfDirectory(at: tombstone, includingPropertiesForKeys: nil)) ?? []
        where !isStage(url.lastPathComponent) && !(url.pathExtension == "cache" && validKey(url.deletingPathExtension().lastPathComponent)) {
            try? manager.moveItem(at: url, to: directory.appendingPathComponent(url.lastPathComponent))
        }
        tombstoneRemover(tombstone)
    }
    private func prune() throws {
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])
            .filter { $0.pathExtension == "cache" }
        guard files.count > maximumEntries else { return }
        let ordered = files.sorted {
            ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
                < ((try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
        }
        for url in ordered.prefix(max(0, ordered.count - maximumEntries)) { try? FileManager.default.removeItem(at: url) }
    }
    private func file(_ key: String) -> URL { directory.appendingPathComponent(key + ".cache") }
    private static func validKey(_ key: String) -> Bool { key.count == 64 && key.allSatisfy { $0.isHexDigit && !$0.isUppercase } }
}

/// No invented placeholder tokens are sent to providers. A glossary match is
/// emitted verbatim and the surrounding text is translated in plain segments.
public actor CachedGlossarySubtitleTranslator: SubtitleBatchTranslating {
    private let underlying: any SubtitleTextTranslating
    private let cache: TranslationCacheStore?
    private let engineIdentity: String
    private let glossary: [SubtitleGlossaryEntry]
    /// The underlying translator when it takes numbered batches (see `SubtitleBatchTranslating`); nil otherwise.
    private let batchUnderlying: (any SubtitleBatchTranslating)?
    /// Equal to the underlying translator's limits, nil when it has none: this wrapper then behaves as it always did.
    public nonisolated let batchLimits: SubtitleBatchLimits?
    public nonisolated let maximumConcurrentBatches: Int
    public init(underlying: any SubtitleTextTranslating, cache: TranslationCacheStore? = nil,
                engineIdentity: String, glossary: [SubtitleGlossaryEntry] = []) throws {
        guard glossary.count <= 256, glossary.allSatisfy({ !$0.source.isEmpty && $0.source.count <= 256 && !$0.target.isEmpty
            && $0.target.count <= 1024 && !$0.source.contains(where: { $0.isNewline }) && !$0.target.contains(where: { $0.isNewline }) }) else {
            throw SubtitleTranslationError.invalidTranslation
        }
        self.underlying = underlying; self.cache = cache; self.engineIdentity = engineIdentity
        self.glossary = glossary.sorted { $0.source.count > $1.source.count }
        let batcher = (underlying as? any SubtitleBatchTranslating).flatMap { $0.batchLimits == nil ? nil : $0 }
        self.maximumConcurrentBatches = batcher?.maximumConcurrentBatches ?? 1
        self.batchUnderlying = batcher
        self.batchLimits = batcher?.batchLimits
    }
    public func translate(_ text: String, sourceLanguage: String, targetLanguage: String) async throws -> String {
        try Task.checkCancellation()
        let key = TranslationCacheStore.digest(engine: engineIdentity, sourceLanguage: sourceLanguage,
            targetLanguage: targetLanguage, text: text, glossary: glossary)
        if let hit = await cache?.value(for: key) { return hit }
        var output = "", cursor = text.startIndex
        while cursor < text.endIndex {
            var selected: (Range<String.Index>, SubtitleGlossaryEntry)?
            for entry in glossary {
                var searchStart = cursor
                while searchStart < text.endIndex,
                      let range = text.range(of: entry.source, range: searchStart..<text.endIndex) {
                    if Self.wordBoundaryAllows(text, range: range, term: entry.source) {
                        if selected == nil || range.lowerBound < selected!.0.lowerBound { selected = (range, entry) }
                        break
                    }
                    searchStart = text.index(after: range.lowerBound)
                }
            }
            guard let (range, entry) = selected else {
                output += try await translateFragment(String(text[cursor...]), source: sourceLanguage, target: targetLanguage)
                break
            }
            output += try await translateFragment(String(text[cursor..<range.lowerBound]), source: sourceLanguage, target: targetLanguage)
            output += entry.target
            cursor = range.upperBound
        }
        try Task.checkCancellation()
        // Cache is an optimization. A full disk or unavailable cache must not turn
        // a completed provider response into a failed translation job.
        try? await cache?.put(output, for: key)
        return output
    }
    /// A batch: lines that hit the cache are answered from it, lines that contain a glossary term go one by one through the
    /// glossary path (the term is emitted as it is), the rest is sent to the underlying translator as one batch.
    public func translateBatch(_ lines: [String], before: [String], after: [String],
                               sourceLanguage: String, targetLanguage: String) async throws -> SubtitleBatchResult {
        guard let batcher = batchUnderlying else { throw SubtitleTranslationError.invalidTranslation }
        var outputs = [String?](repeating: nil, count: lines.count)
        var pending: [Int] = []
        var failure: (any Error)?
        for (index, line) in lines.enumerated() {
            try Task.checkCancellation()
            if containsGlossaryTerm(line) {
                do { outputs[index] = try await translate(line, sourceLanguage: sourceLanguage, targetLanguage: targetLanguage) }
                catch is CancellationError { throw CancellationError() }
                catch let error as SubtitleTranslationError {
                    if case .openAI(let reason) = error, reason.isFatal { throw error }
                    failure = error
                }
                continue
            }
            let key = TranslationCacheStore.digest(engine: engineIdentity, sourceLanguage: sourceLanguage,
                targetLanguage: targetLanguage, text: line, glossary: glossary)
            if let hit = await cache?.value(for: key) { outputs[index] = hit } else { pending.append(index) }
        }
        if !pending.isEmpty {
            let result = try await batcher.translateBatch(pending.map { lines[$0] }, before: before, after: after,
                                                          sourceLanguage: sourceLanguage, targetLanguage: targetLanguage)
            try Task.checkCancellation()
            if let reason = result.failure { failure = reason }
            for (offset, index) in pending.enumerated() {
                guard offset < result.outputs.count, let output = result.outputs[offset] else { continue }
                outputs[index] = output
                let key = TranslationCacheStore.digest(engine: engineIdentity, sourceLanguage: sourceLanguage,
                    targetLanguage: targetLanguage, text: lines[index], glossary: glossary)
                try? await cache?.put(output, for: key)
            }
        }
        return .init(outputs: outputs, failure: outputs.contains { $0 == nil } ? failure : nil)
    }
    private func containsGlossaryTerm(_ text: String) -> Bool {
        glossary.contains { entry in
            var searchStart = text.startIndex
            while searchStart < text.endIndex, let range = text.range(of: entry.source, range: searchStart..<text.endIndex) {
                if Self.wordBoundaryAllows(text, range: range, term: entry.source) { return true }
                searchStart = text.index(after: range.lowerBound)
            }
            return false
        }
    }
    private func translateFragment(_ text: String, source: String, target: String) async throws -> String {
        guard let first = text.firstIndex(where: { !$0.isWhitespace }), let last = text.lastIndex(where: { !$0.isWhitespace }) else { return text }
        let after = text.index(after: last)
        let translated = try await underlying.translate(String(text[first..<after]), sourceLanguage: source, targetLanguage: target)
        try Task.checkCancellation()
        return String(text[..<first]) + translated + String(text[after...])
    }
    private static func wordBoundaryAllows(_ text: String, range: Range<String.Index>, term: String) -> Bool {
        let asciiWord = term.unicodeScalars.allSatisfy { $0.value < 128 && (CharacterSet.alphanumerics.contains($0) || $0 == "_") }
        guard asciiWord else { return true }
        func isWord(_ value: Character) -> Bool { value.isLetter || value.isNumber || value == "_" }
        return (range.lowerBound == text.startIndex || !isWord(text[text.index(before: range.lowerBound)]))
            && (range.upperBound == text.endIndex || !isWord(text[range.upperBound]))
    }
}
