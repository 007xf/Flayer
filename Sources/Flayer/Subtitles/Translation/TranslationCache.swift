import Foundation
import CryptoKit

/// On-disk entries contain only AES-GCM sealed translations. Source sentences
/// exist only as SHA-256 lookup keys; the encryption key is held in Keychain.
public actor TranslationCacheStore {
    private struct Entry: Codable { let created: Date; let sealed: Data }
    public let directory: URL
    private let encryptionKey: SymmetricKey
    private let maximumAge: TimeInterval
    private let maximumEntries: Int
    private var writes = 0

    public init(directory: URL, encryptionKey: Data, maximumAge: TimeInterval = 30 * 86400,
                maximumEntries: Int = 10000) throws {
        guard directory.isFileURL, encryptionKey.count == 32 else { throw SubtitleTranslationError.invalidDestination }
        self.directory = directory
        self.encryptionKey = SymmetricKey(data: encryptionKey)
        self.maximumAge = max(0, maximumAge)
        self.maximumEntries = max(1, min(50000, maximumEntries))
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
        guard validKey(key) else { return nil }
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
        guard validKey(key), !text.isEmpty, text.utf8.count <= 128 * 1024 else { throw SubtitleTranslationError.invalidTranslation }
        let sealed = try AES.GCM.seal(Data(text.utf8), using: encryptionKey, authenticating: Data(key.utf8))
        guard let combined = sealed.combined else { throw SubtitleTranslationError.invalidResponse }
        let url = file(key)
        try JSONEncoder().encode(Entry(created: Date(), sealed: combined)).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        writes += 1
        if writes == 1 || writes % 64 == 0 { try prune() }
    }
    public func clear() throws {
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        for url in files where url.pathExtension == "cache" { try FileManager.default.removeItem(at: url) }
    }
    private func prune() throws {
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])
            .filter { $0.pathExtension == "cache" }
        let ordered = files.sorted {
            ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
                < ((try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
        }
        for url in ordered.prefix(max(0, ordered.count - maximumEntries)) { try? FileManager.default.removeItem(at: url) }
    }
    private func file(_ key: String) -> URL { directory.appendingPathComponent(key + ".cache") }
    private func validKey(_ key: String) -> Bool { key.count == 64 && key.allSatisfy { $0.isHexDigit && !$0.isUppercase } }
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
    public init(underlying: any SubtitleTextTranslating, cache: TranslationCacheStore? = nil,
                engineIdentity: String, glossary: [SubtitleGlossaryEntry] = []) throws {
        guard glossary.count <= 256, glossary.allSatisfy({ !$0.source.isEmpty && $0.source.count <= 256 && !$0.target.isEmpty
            && $0.target.count <= 1024 && !$0.source.contains(where: { $0.isNewline }) && !$0.target.contains(where: { $0.isNewline }) }) else {
            throw SubtitleTranslationError.invalidTranslation
        }
        self.underlying = underlying; self.cache = cache; self.engineIdentity = engineIdentity
        self.glossary = glossary.sorted { $0.source.count > $1.source.count }
        let batcher = (underlying as? any SubtitleBatchTranslating).flatMap { $0.batchLimits == nil ? nil : $0 }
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
