import Foundation

@MainActor
final class FlayerTranscriptCache {
    static let shared = FlayerTranscriptCache(directory: defaultDirectory)

    private static var defaultDirectory: URL {
        if let root = FlayerUITestEnvironment.rootURL {
            return root.appendingPathComponent("05 面板缓存/Transcripts", isDirectory: true)  // l10n-ignore
        }
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Flayer/Transcripts", isDirectory: true)
    }

    private let directory: URL
    private(set) var generation = UUID()

    init(directory: URL) {
        self.directory = directory
    }

    func write(_ transcript: String, name: String, generation: UUID) throws -> URL {
        guard generation == self.generation else { throw CancellationError() }
        // Translation writes beside its source. Each generation has its own folder so that new
        // transcriptions cannot recreate a directory an older translation was writing to.
        let folder = directory.appendingPathComponent(generation.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name)
        try transcript.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    func clear() {
        generation = UUID()
        try? FileManager.default.removeItem(at: directory)
    }
}
