import Foundation

enum PlaybackDirectoryProbe {
    /// Blocking filesystem calls stay off the main actor. A blocked syscall may still need
    /// to return, but cancellation reaches the worker and prevents publication of its result.
    static func run<T: Sendable>(
        _ scan: @escaping @Sendable () async throws -> T,
        afterScan: (@Sendable () async -> Void)? = nil
    ) async throws -> T {
        try Task.checkCancellation()
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try await scan()
        }
        return try await withTaskCancellationHandler(operation: {
            let result = await worker.result
            if let afterScan { await afterScan() }
            try Task.checkCancellation()
            return try result.get()
        }, onCancel: { worker.cancel() })
    }

    static func playlist(at url: URL, afterScan: (@Sendable () async -> Void)? = nil) async throws -> [MediaSource] {
        try await run({
            let entries = try PlaylistCodec.parse(url: url)
            try Task.checkCancellation()
            return entries.map(\.source)
        }, afterScan: afterScan)
    }
}

extension PlaybackCoordinator {
    nonisolated static func folderMediaFiles(in url: URL) -> [URL] {
        (try? scanFolder(in: url)) ?? []
    }

    nonisolated static func scanFolder(in url: URL, checkpoint: () throws -> Void = { try Task.checkCancellation() }) throws -> [URL] {
        try checkpoint()
        let files = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
        var media = [URL]()
        while true {
            try checkpoint()
            guard let next = files?.nextObject() as? URL else { break }
            if PlaylistStore.isMediaFile(next) { media.append(next) }
        }
        return media.sorted { $0.path < $1.path }
    }

    nonisolated static func similarFiles(to file: URL, policy: SimilarFilesPolicy) -> [URL]? {
        try? scanSiblings(of: file, policy: policy)
    }

    nonisolated static func scanSiblings(of file: URL, policy: SimilarFilesPolicy) throws -> [URL]? {
        try Task.checkCancellation()
        let folder = file.deletingLastPathComponent()
        guard let items = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) else { return nil }
        if policy == .selected { return [file] }
        let stem = policy == .similar ? similarityStem(file.deletingPathExtension().lastPathComponent) : nil
        let kind = PlaylistStore.isAudioFile(file)
        let media = try items.filter { item in
            try Task.checkCancellation()
            guard PlaylistStore.isMediaFile(item), !PlaylistStore.isPlaylistFile(item) else { return false }
            guard let stem else { return true }
            return kind == PlaylistStore.isAudioFile(item) && stem == similarityStem(item.deletingPathExtension().lastPathComponent)
        }
        try Task.checkCancellation()
        return media.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    /// Name with digits, brackets and separators removed: "Show S01E03 [1080p]" → "show s e p".
    nonisolated static func similarityStem(_ name: String) -> String {
        name.lowercased()
            .replacingOccurrences(of: #"\[[^\]]*\]|\([^)]*\)|【[^】]*】"#, with: " ", options: .regularExpression)  // l10n-ignore
            .replacingOccurrences(of: #"\d+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"[\s._\-]+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }
}
