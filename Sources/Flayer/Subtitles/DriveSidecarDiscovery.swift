import Foundation

struct DiscoveredSubtitle: Sendable {
    let url: URL
    let candidate: SubtitleLocator.Candidate
    let originalURL: URL?
    var language: String? { candidate.language }

    init(url: URL, candidate: SubtitleLocator.Candidate, originalURL: URL? = nil) {
        self.url = url
        self.candidate = candidate
        self.originalURL = originalURL
    }

    init(url: URL, language: String?) {
        self.init(url: url, candidate: .init(url: url, score: 0, language: language))
    }
}

enum DriveSidecarDiscovery {
    /// At most this many subtitles are kept, and at most `maximumAttempts` downloads are started, whether they succeed
    /// or not: one listing with many matching names must not cause an unbounded series of downloads.
    static let maximumSubtitles = 4
    static let maximumAttempts = 8

    static func find(_ source: MediaSource, using drives: any RemoteDriveResolving,
                     languages: [String], interfaceLanguage: String = FlayerL10n.current.rawValue,
                     excluding: Set<URL> = [],
                     hostScheduler: RemoteCacheHostScheduler? = nil,
                     sidecarScope: RemoteCacheHostScheduler.SidecarScope? = nil) async -> [DiscoveredSubtitle] {
        guard source.driveID != nil, !Task.isCancelled else { return [] }
        let listing: RemoteDriveSidecarListing?
        if let scheduled = drives as? any RemoteDriveSidecarScheduling {
            listing = try? await scheduled.siblingSidecars(of: source, hostScheduler: hostScheduler, sidecarScope: sidecarScope)
        } else if let hostScheduler, let host = RemoteCacheHostScheduler.originKey(for: source.url) {
            listing = try? await {
                let permit = try await hostScheduler.acquireSidecar(host: host, scope: sidecarScope)
                defer { permit.release() }
                return try await drives.siblingSidecars(of: source)
            }()
        } else {
            listing = try? await drives.siblingSidecars(of: source)
        }
        guard let listing, !Task.isCancelled else { return [] }
        var lookup: [URL: NetworkShareEntry] = [:]
        let urls = listing.subtitles.compactMap { entry -> URL? in
            guard entry.kind == .subtitle, !excluding.contains(entry.url), lookup[entry.url] == nil else { return nil }
            lookup[entry.url] = entry
            return entry.url
        }
        let base = source.url.deletingPathExtension().lastPathComponent
        let candidates = SubtitleLocator.rankedCandidates(forBase: base, among: urls, preferredLanguages: languages,
                                                          interfaceLanguage: interfaceLanguage,
                                                          siblingVideos: listing.videos)
        var found: [DiscoveredSubtitle] = []
        var attempts = 0
        var hasFullSubtitle = false
        let lastFullIndex = candidates.lastIndex { !$0.isForced }
        for (index, candidate) in candidates.enumerated() {
            guard attempts < maximumAttempts, !Task.isCancelled else { break }
            let fullSubtitlePending = !hasFullSubtitle && (lastFullIndex ?? -1) >= index
            if found.count == maximumSubtitles && !fullSubtitlePending { break }
            // Reserve a slot and a final download attempt for a full subtitle when one is still available.
            if candidate.isForced && fullSubtitlePending
                && (found.count == maximumSubtitles || attempts == maximumAttempts - 1) { continue }
            attempts += 1
            guard let entry = lookup[candidate.url] else { continue }
            let url: URL
            do {
                if let scheduled = drives as? any RemoteDriveSidecarScheduling {
                    url = try await scheduled.downloadSubtitle(entry, for: source, hostScheduler: hostScheduler, sidecarScope: sidecarScope)
                } else if let hostScheduler, let host = RemoteCacheHostScheduler.originKey(for: entry.url) {
                    let permit = try await hostScheduler.acquireSidecar(host: host, scope: sidecarScope)
                    defer { permit.release() }
                    url = try await drives.downloadSubtitle(entry, for: source)
                } else {
                    url = try await drives.downloadSubtitle(entry, for: source)
                }
            }
            catch {
                if !Task.isCancelled {
                    Log.subtitles.debug("Skipped remote sidecar \(candidate.url.lastPathComponent, privacy: .private): \(error.localizedDescription, privacy: .private)")
                }
                continue
            }
            if found.count == maximumSubtitles { discard([found.removeLast()]) }
            found.append(DiscoveredSubtitle(url: url, candidate: candidate, originalURL: candidate.url))
            hasFullSubtitle = hasFullSubtitle || !candidate.isForced
        }
        if Task.isCancelled {
            discard(found)
            return []
        }
        return found
    }

    /// For results of `find` only: each URL belongs to its own temporary download folder. The file goes first; the
    /// folder is removed only when nothing else is left in it.
    static func discard(_ subtitles: [DiscoveredSubtitle]) {
        let fileManager = FileManager.default
        for item in subtitles {
            try? fileManager.removeItem(at: item.url)
            let folder = item.url.deletingLastPathComponent()
            if (try? fileManager.contentsOfDirectory(atPath: folder.path))?.isEmpty == true {
                try? fileManager.removeItem(at: folder)
            }
        }
    }
}
