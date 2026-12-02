import Foundation

/// Discovers unplayed or sibling video files for a Home title from local folders and already-ready remote drives.
/// Never launches helper processes, never prompts, never caches to disk, and never logs paths or URLs.
final class TitleDetailFolderDiscoverer: @unchecked Sendable {
    struct DiscoveredEntry: Sendable, Equatable {
        let url: URL
        let isDirectory: Bool
        let name: String

        init(url: URL, isDirectory: Bool, name: String) {
            self.url = url
            self.isDirectory = isDirectory
            self.name = name
        }
    }

    static let maximumFolders = 4
    static let maximumFilmFolders = 4
    static let defaultCacheLifetime: TimeInterval = 60
    private static let maximumCachedFolders = 64

    struct DiscoveryResult: Sendable {
        var episodeFiles: [TitleDetailFile] = []
        var filmFiles: [TitleDetailFile] = []

        var isEmpty: Bool { episodeFiles.isEmpty && filmFiles.isEmpty }
    }

    private struct CacheEntry {
        let expiresAt: Date
        let entries: [DiscoveredEntry]
    }

    private let drives: any RemoteDriveResolving
    private let acceptsRemote: @Sendable (URL) -> Bool
    private let listLocalFolder: @Sendable (URL) -> [DiscoveredEntry]?
    private let readWatchStates: @Sendable ([String]) async -> [String: DriveWatchState]
    private let clock: @Sendable () -> Date
    private let cacheLifetime: TimeInterval
    private let lock = NSLock()
    private var cache: [String: CacheEntry] = [:]

    init(
        drives: any RemoteDriveResolving = RemoteDriveRegistry.live,
        acceptsRemote: @escaping @Sendable (URL) -> Bool = { RemoteDriveRegistry.live.owns($0) },
        listLocalFolder: @escaping @Sendable (URL) -> [DiscoveredEntry]? = { TitleDetailFolderDiscoverer.defaultListLocalFolder($0) },
        readWatchStates: @escaping @Sendable ([String]) async -> [String: DriveWatchState] = { _ in [:] },
        clock: @escaping @Sendable () -> Date = { Date() },
        cacheLifetime: TimeInterval = TitleDetailFolderDiscoverer.defaultCacheLifetime
    ) {
        self.drives = drives
        self.acceptsRemote = acceptsRemote
        self.listLocalFolder = listLocalFolder
        self.readWatchStates = readWatchStates
        self.clock = clock
        self.cacheLifetime = cacheLifetime
    }

    func clearCache() {
        lock.lock()
        cache.removeAll()
        lock.unlock()
    }

    /// Discovers additional matching files from the distinct parent folders of `existingFiles` (plus one level
    /// of sibling season folders when a parent is a bare season folder), capped at `maximumFolders`.
    func discover(existingFiles: [TitleDetailFile], keys: Set<String>, isSeries: Bool) async -> [TitleDetailFile] {
        await discoverAll(existingFiles: existingFiles, keys: keys, isSeries: isSeries).episodeFiles
    }

    /// Discovers both sibling episode files and direct video files inside sibling films folders (`剧场版`,
    /// `剧场版合集`, `Movies`, etc.) under the series root (Decision 1). Works for local folders and already-ready
    /// remote drives without launching helper processes; deeper subfolders of a films folder are ignored.
    func discoverAll(
        existingFiles: [TitleDetailFile],
        existingFilmURLs: [URL] = [],
        keys: Set<String>,
        isSeries: Bool
    ) async -> DiscoveryResult {
        guard !Task.isCancelled, (!existingFiles.isEmpty || !existingFilmURLs.isEmpty), !keys.isEmpty else {
            return DiscoveryResult()
        }
        let suffix = HomeModelBuilder.filmKeySuffix
        let searchKeys = keys.union(keys.filter { $0.hasSuffix(suffix) }.map { String($0.dropLast(suffix.count)) })
        guard !searchKeys.isEmpty else { return DiscoveryResult() }
        let seriesBaseKeys = Set(searchKeys.map(SeriesFilmRules.baseKey(of:))).filter { !$0.isEmpty }

        var foldersToList: [URL] = []
        var seenFolders = Set<String>()
        func enqueueFolder(_ folder: URL) {
            guard foldersToList.count < Self.maximumFolders else { return }
            let key = Self.folderKey(folder)
            guard seenFolders.insert(key).inserted else { return }
            foldersToList.append(folder)
        }

        var filmFoldersToList: [URL] = []
        var seenFilmFolders = Set<String>()
        func enqueueFilmFolder(_ folder: URL) {
            guard filmFoldersToList.count < Self.maximumFilmFolders else { return }
            let key = Self.folderKey(folder)
            guard seenFilmFolders.insert(key).inserted else { return }
            filmFoldersToList.append(folder)
        }

        for file in existingFiles {
            for url in file.allURLs {
                guard foldersToList.count < Self.maximumFolders else { break }
                if url.isFileURL {
                    enqueueFolder(url.standardizedFileURL.deletingLastPathComponent())
                } else if drives.owns(url) {
                    let parent = WebDAVClient.directoryURL(url.deletingLastPathComponent())
                    if drives.owns(parent) { enqueueFolder(parent) }
                }
            }
            if foldersToList.count >= Self.maximumFolders { break }
        }

        // Compute verified series root directories strictly from episode/special files (never from member films,
        // which may live in a shared library `/Movies/` folder via Rule B or manual placement).
        var verifiedSeriesRoots: [URL] = []
        var verifiedSeriesRootKeys = Set<String>()
        func addVerifiedSeriesRoot(_ root: URL) {
            let normalized: URL = root.isFileURL ? root.standardizedFileURL : WebDAVClient.directoryURL(root)
            if !normalized.isFileURL, !drives.owns(normalized) { return }
            let key = SeriesFilmRules.directoryKey(for: normalized)
            guard verifiedSeriesRootKeys.insert(key).inserted else { return }
            verifiedSeriesRoots.append(normalized)
        }

        // Candidate bare-season-folder parents whose own name differs in script from the file title
        // (e.g. `动漫/（2006）星环战记/S01/[Group] Hoshi no Wa - 01.mkv`): promoted to verified only when
        // listing the root shows no other series' folders or direct episodes.
        var candidateSeriesRoots: [URL] = []
        var seenCandidateRoots = Set<String>()
        func addCandidateSeriesRoot(_ root: URL) {
            let normalized: URL = root.isFileURL ? root.standardizedFileURL : WebDAVClient.directoryURL(root)
            if !normalized.isFileURL, !drives.owns(normalized) { return }
            let key = SeriesFilmRules.directoryKey(for: normalized)
            guard !verifiedSeriesRootKeys.contains(key), seenCandidateRoots.insert(key).inserted else { return }
            candidateSeriesRoots.append(normalized)
        }

        if isSeries {
            for file in existingFiles {
                for url in file.allURLs {
                    if !url.isFileURL, !drives.owns(url) { continue }
                    if let root = SeriesFilmRules.seriesRootDirectory(forEpisodeURL: url, seriesBaseKeys: seriesBaseKeys) {
                        addVerifiedSeriesRoot(root)
                    } else if let candidate = SeriesFilmRules.candidateSeasonParentRoot(forEpisodeURL: url) {
                        addCandidateSeriesRoot(candidate)
                    }
                }
            }
            for candidate in candidateSeriesRoots {
                guard !Task.isCancelled else { return DiscoveryResult() }
                guard let siblings = await listFolder(candidate) else { continue }
                if Self.isUncontestedSeriesRoot(candidate, siblings: siblings, seriesBaseKeys: seriesBaseKeys) {
                    addVerifiedSeriesRoot(candidate)
                }
            }
            // Seed a film folder from an existing member film ONLY when it sits directly inside a films folder
            // directly inside one of this series' verified root directories; never enqueue its grandparent as a root.
            for url in existingFilmURLs {
                if !url.isFileURL, !drives.owns(url) { continue }
                guard SeriesFilmRules.isFileDirectlyInFilmsFolder(fileURL: url, seriesRootKeys: verifiedSeriesRootKeys),
                      let parent = SeriesFilmRules.parentDirectory(of: url) else { continue }
                let target: URL = parent.isFileURL ? parent.standardizedFileURL : WebDAVClient.directoryURL(parent)
                if !target.isFileURL, !drives.owns(target) { continue }
                enqueueFilmFolder(target)
            }
        }

        guard !foldersToList.isEmpty || !filmFoldersToList.isEmpty else { return DiscoveryResult() }

        // Expand one level of sibling season folders (within `maximumFolders`) for episode folders.
        var seasonExpansionRoots: [URL] = []
        var seenSeasonRoots = Set<String>()
        func enqueueSeasonRoot(_ root: URL) {
            let key = Self.folderKey(root)
            guard seenSeasonRoots.insert(key).inserted else { return }
            if !root.isFileURL, !drives.owns(root) { return }
            seasonExpansionRoots.append(root)
        }

        let initialFolders = foldersToList
        for folder in initialFolders {
            guard !Task.isCancelled else { return DiscoveryResult() }
            let folderName = folder.lastPathComponent
            guard !folderName.isEmpty, folderName != "/" else { continue }
            if MediaTitleParser.seasonNumber(ofFolderName: folderName) != nil {
                let root: URL = folder.isFileURL
                    ? folder.deletingLastPathComponent().standardizedFileURL
                    : WebDAVClient.directoryURL(folder.deletingLastPathComponent())
                if Self.folderKey(root) != Self.folderKey(folder) {
                    enqueueSeasonRoot(root)
                }
            }
        }

        for root in seasonExpansionRoots {
            guard !Task.isCancelled else { return DiscoveryResult() }
            guard foldersToList.count < Self.maximumFolders else { break }
            guard let siblings = await listFolder(root) else { continue }
            let seasonFolders = siblings
                .filter { $0.isDirectory && MediaTitleParser.seasonNumber(ofFolderName: $0.name) != nil }
                .sorted { left, right in
                    let ls = MediaTitleParser.seasonNumber(ofFolderName: left.name) ?? Int.max
                    let rs = MediaTitleParser.seasonNumber(ofFolderName: right.name) ?? Int.max
                    if ls != rs { return ls < rs }
                    return left.name.localizedStandardCompare(right.name) == .orderedAscending
                }
            for sibling in seasonFolders where foldersToList.count < Self.maximumFolders {
                let target = sibling.url.isFileURL ? sibling.url.standardizedFileURL : WebDAVClient.directoryURL(sibling.url)
                enqueueFolder(target)
            }
        }

        // Expand sibling films folders ONLY under verified series roots (separate `maximumFilmFolders` cap so
        // 4 season folders never crowd out `剧场版合集/`).
        if isSeries {
            for root in verifiedSeriesRoots {
                guard !Task.isCancelled else { return DiscoveryResult() }
                guard filmFoldersToList.count < Self.maximumFilmFolders else { break }
                guard let siblings = await listFolder(root) else { continue }
                let filmFolders = siblings
                    .filter { $0.isDirectory && SeriesFilmRules.isFilmsFolderName($0.name) }
                    .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                for sibling in filmFolders where filmFoldersToList.count < Self.maximumFilmFolders {
                    let target = sibling.url.isFileURL ? sibling.url.standardizedFileURL : WebDAVClient.directoryURL(sibling.url)
                    enqueueFilmFolder(target)
                }
            }
        }

        var knownPaths = Set(existingFiles.flatMap { $0.allURLs.map { Self.normalizedPath(for: $0) } })
        var knownFilmPaths = knownPaths.union(existingFilmURLs.map { Self.normalizedPath(for: $0) })

        var candidates: [(url: URL, path: String, parsed: ParsedMediaTitle)] = []
        for folder in foldersToList {
            guard !Task.isCancelled else { return DiscoveryResult() }
            guard let entries = await listFolder(folder) else { continue }
            for entry in entries where !entry.isDirectory {
                let url = entry.url
                guard PlaylistStore.isMediaFile(url), !PlaylistStore.isAudioFile(url), !PlaylistStore.isPlaylistFile(url) else { continue }
                if !url.isFileURL { guard acceptsRemote(url) else { continue } }
                let path = Self.normalizedPath(for: url)
                guard knownPaths.insert(path).inserted else { continue }
                let parsed = url.isFileURL ? MediaTitleParser.parse(url: url) : MediaTitleParser.parse(path: url.path)
                guard Self.matches(parsed: parsed, searchKeys: searchKeys, isSeries: isSeries) else { continue }
                candidates.append((url, path, parsed))
                knownFilmPaths.insert(path)
            }
        }

        var filmCandidates: [(url: URL, path: String)] = []
        if isSeries {
            for filmFolder in filmFoldersToList {
                guard !Task.isCancelled else { return DiscoveryResult() }
                guard let entries = await listFolder(filmFolder) else { continue }
                // Only direct child video files; deeper subfolders of the films folder are ignored (Decision 1).
                for entry in entries where !entry.isDirectory {
                    let url = entry.url
                    guard PlaylistStore.isMediaFile(url), !PlaylistStore.isAudioFile(url), !PlaylistStore.isPlaylistFile(url) else { continue }
                    if !url.isFileURL { guard acceptsRemote(url) else { continue } }
                    let path = Self.normalizedPath(for: url)
                    guard knownFilmPaths.insert(path).inserted else { continue }
                    filmCandidates.append((url, path))
                }
            }
        }

        guard (!candidates.isEmpty || !filmCandidates.isEmpty), !Task.isCancelled else { return DiscoveryResult() }
        let allPaths = candidates.map(\.path) + filmCandidates.map(\.path)
        let states = await readWatchStates(allPaths)
        guard !Task.isCancelled else { return DiscoveryResult() }

        let episodeFiles: [TitleDetailFile] = candidates.map { item in
            let state = states[item.path]
            let resolution: TitleDetailTechnicalFacts.Resolution? = {
                guard let width = state?.videoWidth, let height = state?.videoHeight, width > 0, height > 0 else { return nil }
                return .init(width: width, height: height)
            }()
            let ext = item.url.pathExtension.lowercased()
            let technical = TitleDetailTechnicalFacts(
                container: ext.isEmpty ? nil : ext,
                resolution: resolution,
                audioTrackCount: state?.audioTrackCount,
                subtitleTrackCount: state?.subtitleTrackCount
            )
            let title = item.url.deletingPathExtension().lastPathComponent
            return TitleDetailFile(
                id: TitleDetailFile.ephemeralID(for: item.url),
                url: item.url,
                title: title,
                season: item.parsed.season,
                seasonEnd: item.parsed.seasonEnd,
                episode: item.parsed.episode,
                episodeEnd: item.parsed.episodeEnd,
                episodeTitle: item.parsed.episodeTitle,
                isSpecial: item.parsed.kind == .special,
                fractionalEpisode: item.parsed.fractionalEpisode,
                specialTag: item.parsed.specialTag,
                duration: state?.duration ?? 0,
                resumePosition: state?.position ?? 0,
                watched: state?.watched ?? false,
                lastPlayed: state?.lastPlayed,
                technical: technical
            )
        }

        let filmFiles: [TitleDetailFile] = filmCandidates.map { item in
            let state = states[item.path]
            let resolution: TitleDetailTechnicalFacts.Resolution? = {
                guard let width = state?.videoWidth, let height = state?.videoHeight, width > 0, height > 0 else { return nil }
                return .init(width: width, height: height)
            }()
            let ext = item.url.pathExtension.lowercased()
            let technical = TitleDetailTechnicalFacts(
                container: ext.isEmpty ? nil : ext,
                resolution: resolution,
                audioTrackCount: state?.audioTrackCount,
                subtitleTrackCount: state?.subtitleTrackCount
            )
            let title = item.url.deletingPathExtension().lastPathComponent
            return TitleDetailFile(
                id: TitleDetailFile.ephemeralID(for: item.url),
                url: item.url,
                title: title,
                season: nil,
                episode: nil,
                isSpecial: false,
                duration: state?.duration ?? 0,
                resumePosition: state?.position ?? 0,
                watched: state?.watched ?? false,
                lastPlayed: state?.lastPlayed,
                technical: technical
            )
        }

        return DiscoveryResult(episodeFiles: episodeFiles, filmFiles: filmFiles)
    }

    // MARK: Listing & cache

    private func listFolder(_ folder: URL) async -> [DiscoveredEntry]? {
        guard !Task.isCancelled else { return nil }
        let key = folder.isFileURL
            ? Self.folderKey(folder)
            : "\(drives.resolutionCacheRevision)|\(Self.folderKey(folder))"
        let now = clock()
        if let cached = cachedEntries(for: key, now: now) { return cached }
        let listed: [DiscoveredEntry]?
        if folder.isFileURL {
            listed = listLocalFolder(folder)
        } else {
            guard drives.owns(folder) else { return nil }
            listed = await drives.listIfReady(RemoteDriveFolder(url: WebDAVClient.directoryURL(folder)))?.map {
                DiscoveredEntry(url: $0.url, isDirectory: $0.kind == .folder, name: $0.name)
            }
        }
        guard !Task.isCancelled, let listed else { return nil }
        if cacheLifetime > 0 {
            storeCache(listed, for: key, expiresAt: clock().addingTimeInterval(cacheLifetime))
        }
        return listed
    }

    private func cachedEntries(for key: String, now: Date) -> [DiscoveredEntry]? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = cache[key] else { return nil }
        if entry.expiresAt > now { return entry.entries }
        cache.removeValue(forKey: key)
        return nil
    }

    private func storeCache(_ entries: [DiscoveredEntry], for key: String, expiresAt: Date) {
        lock.lock()
        defer { lock.unlock() }
        if cache.count >= Self.maximumCachedFolders { cache.removeAll(keepingCapacity: true) }
        cache[key] = CacheEntry(expiresAt: expiresAt, entries: entries)
    }

    static func defaultListLocalFolder(_ folder: URL, limit: Int = WebDAVClient.entryLimit) -> [DiscoveredEntry]? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
        guard let enumerator = FileManager.default.enumerator(
            at: folder,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
        ) else { return nil }
        var entries: [DiscoveredEntry] = []
        for case let url as URL in enumerator {
            guard entries.count < limit else { return nil }
            if entries.count % 256 == 0, Task.isCancelled { return nil }
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            entries.append(DiscoveredEntry(url: url.standardizedFileURL, isDirectory: isDir, name: url.lastPathComponent))
        }
        return entries
    }

    // MARK: Matching & normalization

    /// True when a candidate bare-season-folder parent (`root`, already known not to be a generic container folder
    /// like `Downloads` or `TV`) holds no sibling folders or direct episode files belonging to another series.
    static func isUncontestedSeriesRoot(_ root: URL, siblings: [DiscoveredEntry], seriesBaseKeys: Set<String>) -> Bool {
        let rootBase = SeriesFilmRules.baseKey(of: MediaTitleParser.parse(name: root.lastPathComponent, isFolder: true).titleKey)
        let allowedBaseKeys: Set<String> = rootBase.isEmpty ? seriesBaseKeys : seriesBaseKeys.union([rootBase])
        for entry in siblings {
            let trimmed = entry.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix(".") else { continue }
            if entry.isDirectory {
                if MediaTitleParser.seasonNumber(ofFolderName: trimmed) != nil { continue }
                if SeriesFilmRules.isFilmsFolderName(trimmed) { continue }
                if SeriesFilmRules.isAncillarySeriesSubfolderName(trimmed) { continue }
                let folderBase = SeriesFilmRules.baseKey(of: MediaTitleParser.parse(name: trimmed, isFolder: true).titleKey)
                if folderBase.isEmpty || allowedBaseKeys.contains(folderBase) { continue }
                return false
            } else {
                let url = entry.url
                guard PlaylistStore.isMediaFile(url), !PlaylistStore.isAudioFile(url), !PlaylistStore.isPlaylistFile(url) else { continue }
                let parsed = url.isFileURL ? MediaTitleParser.parse(url: url) : MediaTitleParser.parse(path: url.path)
                guard parsed.kind == .episode || parsed.season != nil || parsed.episode != nil else { continue }
                let fileBase = SeriesFilmRules.baseKey(of: parsed.titleKey)
                if !fileBase.isEmpty && !allowedBaseKeys.contains(fileBase) {
                    return false
                }
            }
        }
        return true
    }

    static func matches(parsed: ParsedMediaTitle, searchKeys: Set<String>, isSeries: Bool) -> Bool {
        let key = parsed.titleKey
        guard !key.isEmpty else { return false }
        guard belongsTo(kind: parsed.kind, isSeries: isSeries) else { return false }
        if searchKeys.contains(key) { return true }
        // A year-less episode in the same folder matches a dated series key of the same base name.
        if isSeries, !key.contains("|") {
            let prefix = key + "|"
            if searchKeys.contains(where: { $0.hasPrefix(prefix) }) { return true }
        }
        return false
    }

    static func belongsTo(kind: MediaTitleKind, isSeries: Bool) -> Bool {
        switch kind {
        case .episode, .special, .seriesFolder: return isSeries
        case .movie, .homeVideo, .recording: return !isSeries
        case .unknown, .extra: return true
        }
    }

    static func normalizedPath(for url: URL) -> String {
        url.isFileURL ? url.standardizedFileURL.path : url.absoluteString
    }

    private static func folderKey(_ url: URL) -> String {
        url.isFileURL ? url.standardizedFileURL.path : WebDAVClient.directoryURL(url).absoluteString
    }
}
