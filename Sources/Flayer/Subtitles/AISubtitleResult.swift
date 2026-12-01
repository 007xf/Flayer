import Darwin
import Foundation

struct AIResultRecord: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case transcript, translation }

    let id: UUID
    let kind: Kind
    let language: String?
    var speechEngine: TranscriptVariant.Engine? = nil
    var modelName: String? = nil
    var translationEngine: FlayerTranslationEngine? = nil
    var createdAt: Date? = nil
    var identity: TranscriptIdentity? = nil
    var transcriptID: UUID? = nil
    var cacheCopy: Bool? = nil

    static func transcript(language: String?, engine: TranscriptVariant.Engine, modelName: String?,
                           identity: TranscriptIdentity?, now: Date) -> Self {
        .init(id: UUID(), kind: .transcript, language: recognizedLanguage(language), speechEngine: engine,
              modelName: modelName, createdAt: now, identity: identity)
    }

    static func translation(language: String?, engine: FlayerTranslationEngine?, transcript: Self?, now: Date) -> Self {
        .init(id: UUID(), kind: .translation, language: recognizedLanguage(language), translationEngine: engine,
              createdAt: now, identity: transcript?.identity, transcriptID: transcript?.id)
    }

    static func recognizedLanguage(_ language: String?) -> String? {
        guard let language, !language.isEmpty, language.lowercased() != "auto" else { return nil }
        return TranscriptionPipelineLanguage.translationCode(language)
    }

    static func whisperModelName(_ model: URL?) -> String? {
        guard let model else { return nil }
        let stem = model.deletingPathExtension().lastPathComponent
        return stem.hasPrefix("ggml-") ? String(stem.dropFirst("ggml-".count)) : stem
    }
}

struct AISubtitleTrackResult: Equatable, Sendable {
    let record: AIResultRecord
    let fileName: String
    let fromCache: Bool
    let canDelete: Bool

    var displayName: String { [headline, engineText].compactMap { $0 }.joined(separator: " · ") }

    /// The kind and the language ("AI 译文 · 简体中文"): the part of the name that tells two results apart; a list row shows it as its
    /// title and the engine under it, so that a narrow row never cuts the language off.
    var headline: String {
        let label = record.kind == .transcript ? FL("AI 识别字幕") : FL("AI 译文")
        let locale = Locale(identifier: FlayerL10n.current.rawValue)
        let language = record.language.map { locale.localizedString(forIdentifier: $0) ?? $0 }
        return [label, language].compactMap { $0 }.joined(separator: " · ")
    }

    /// The engine (and for Whisper the model) that made it; nil when the record does not say.
    var engineText: String? {
        let engine: String?
        switch record.kind {
        case .transcript:
            switch record.speechEngine {
            case .apple: engine = FL("Apple 语音")
            case .whisper: engine = record.modelName.map { "Whisper " + $0 } ?? "Whisper"
            case nil: engine = nil
            }
        case .translation:
            switch record.translationEngine {
            case .apple: engine = FL("Apple 翻译")
            case .deepLX: engine = "DeepLX"
            case .openAICompatible: engine = FL("OpenAI 兼容")
            case nil: engine = nil
            }
        }
        return engine
    }
}

enum AISubtitleDeletionError: LocalizedError, Equatable {
    case outsideManagedFolders
    case notAIResult
    case deletionInProgress
    case couldNotDelete

    var errorDescription: String? {
        switch self {
        case .outsideManagedFolders: FL("只能删除 Flayer 缓存或输出文件夹中的 AI 字幕。")
        case .notAIResult: FL("这条字幕不是可删除的 Flayer AI 结果。")
        case .deletionInProgress: FL("正在删除 AI 字幕，请稍候。")
        case .couldNotDelete: FL("无法删除 AI 字幕。")
        }
    }
}

/// A regular subtitle inside a trusted directory. Validate every relative component without following links.
struct ManagedAISubtitleFile: Sendable {
    let root: URL
    let components: [String]
    var url: URL { components.reduce(root) { $0.appendingPathComponent($1) } }

    init?(url: URL, root: URL) {
        guard url.isFileURL,
              (try? root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]))?.isDirectory == true,
              (try? root.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink != true else { return nil }
        let rawRoot = root.standardizedFileURL.pathComponents
        let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL
        let canonicalComponents = canonicalRoot.pathComponents
        let path = url.standardizedFileURL.pathComponents
        let prefix = path.starts(with: rawRoot) ? rawRoot : canonicalComponents
        guard path.starts(with: prefix), path.count > prefix.count else { return nil }
        let relative = Array(path.dropFirst(prefix.count))
        var checked = canonicalRoot
        for (index, component) in relative.enumerated() {
            checked.appendPathComponent(component)
            guard let values = try? checked.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]),
                  values.isSymbolicLink != true,
                  index == relative.count - 1 ? values.isRegularFile == true : values.isDirectory == true else { return nil }
        }
        self.root = canonicalRoot
        components = relative
    }

    /// Descriptor-relative unlink prevents a directory changed after validation from redirecting a delete.
    func unlinkSubtitleAndRecord() throws {
        try withParent { parent, name in
            for basename in [name, name + "." + AIResultSidecar.extensionName] {
                try Self.unlink(basename, in: parent)
            }
        }
    }

    func unlinkManifest() throws {
        try withParent { parent, name in try Self.unlink(name, in: parent) }
    }

    func replaceManifest(with data: Data) throws {
        try withParent { parent, name in
            let temporary = ".Flayer-AI-" + UUID().uuidString
            let descriptor = openat(parent, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { throw AISubtitleDeletionError.couldNotDelete }
            defer { try? Self.unlink(temporary, in: parent) }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            try handle.write(contentsOf: data)
            try handle.close()
            guard renameat(parent, temporary, parent, name) == 0 else { throw AISubtitleDeletionError.couldNotDelete }
        }
    }

    private func withParent(_ body: (Int32, String) throws -> Void) throws {
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var parent = open("/", flags)
        guard parent >= 0 else { throw AISubtitleDeletionError.couldNotDelete }
        defer { close(parent) }
        for component in root.noFollowPathComponents + components.dropLast() {
            let next = openat(parent, component, flags)
            guard next >= 0 else {
                if errno == ENOENT { return }
                throw AISubtitleDeletionError.couldNotDelete
            }
            close(parent)
            parent = next
        }
        guard let name = components.last else { throw AISubtitleDeletionError.couldNotDelete }
        try body(parent, name)
    }

    private static func unlink(_ name: String, in parent: Int32) throws {
        if unlinkat(parent, name, 0) != 0 && errno != ENOENT {
            throw AISubtitleDeletionError.couldNotDelete
        }
    }
}

extension URL {
    /// Path components for a walk that opens every directory with O_NOFOLLOW. macOS ships /var, /tmp and /etc as
    /// symlinks into /private. They are spelled out so the no-follow rule applies only to links created below them.
    var noFollowPathComponents: [String] {
        var components = Array(pathComponents.dropFirst())
        if let first = components.first, ["var", "tmp", "etc"].contains(first) { components.insert("private", at: 0) }
        return components
    }
}

enum AIResultSidecar {
    static let extensionName = "flayer-ai.json"

    static func url(for subtitle: URL) -> URL { subtitle.appendingPathExtension(extensionName) }

    static func read(_ subtitle: URL) -> AIResultRecord? {
        let sidecar = url(for: subtitle)
        guard let values = try? sidecar.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isSymbolicLink != true, values.isRegularFile == true, (values.fileSize ?? 0) <= 16_384,
              let data = try? Data(contentsOf: sidecar) else { return nil }
        return try? JSONDecoder().decode(AIResultRecord.self, from: data)
    }

    static func write(_ record: AIResultRecord, nextTo subtitle: URL) throws {
        try JSONEncoder().encode(record).write(to: url(for: subtitle), options: .atomic)
    }
}

enum AISubtitleSelection {
    static func isPrimary(_ track: MPVTrack, secondary: Int?) -> Bool {
        track.selected && (track.kind != "sub" || track.id != secondary)
    }

    static func fallback(from primary: Int, removing: Set<Int>, secondary: Int?, available: Set<Int>,
                         urls: [Int: URL], previous: [URL: Int]) -> Int? {
        var candidate = primary
        var visited = Set<Int>()
        while removing.contains(candidate) {
            guard visited.insert(candidate).inserted, let url = urls[candidate], let predecessor = previous[url] else { return nil }
            candidate = predecessor
        }
        return candidate != secondary && available.contains(candidate) ? candidate : nil
    }
}
