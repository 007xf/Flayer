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
    static let maximumUnitFolders = 12
    static let defaultCacheLifetime: TimeInterval = 60
    private static let maximumCachedFolders = 64

    struct DiscoveredSplitSeasonUnit: Sendable, Equatable {
        var seasonNumber: Int
        var folderName: String
        var folderURL: URL
        var files: [TitleDetailFile]
    }

    struct DiscoveryResult: Sendable {
        var episodeFiles: [TitleDetailFile] = []
        var filmFiles: [TitleDetailFile] = []
        var units: [TitleDetailDiscoveredUnit] = []
        var splitSeasonUnits: [DiscoveredSplitSeasonUnit] = []

        var isEmpty: Bool {
            episodeFiles.isEmpty && filmFiles.isEmpty && units.isEmpty && splitSeasonUnits.isEmpty
        }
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
        isSeries: Bool,
        unitScope: SeriesUnitScope? = nil,
        splitSeasons: Set<Int> = []
    ) async -> DiscoveryResult {
        guard !Task.isCancelled, (!existingFiles.isEmpty || !existingFilmURLs.isEmpty), !keys.isEmpty else {
            return DiscoveryResult()
        }
        let effectiveUnitScope = unitScope ?? keys.lazy.compactMap(SeriesUnitScope.parse).first
        if let effectiveUnitScope, isSeries {
            return await discoverIsolatedSplitUnit(
                existingFiles: existingFiles,
                keys: keys,
                unitScope: effectiveUnitScope
            )
        }
        let suffix = HomeModelBuilder.filmKeySuffix
        let searchKeys = keys.union(keys.filter { $0.hasSuffix(suffix) }.map { String($0.dropLast(suffix.count)) })
        guard !searchKeys.isEmpty else { return DiscoveryResult() }
        let seriesBaseKeys = Set(searchKeys.map(SeriesFilmRules.baseKey(of:))).filter { !$0.isEmpty }

        var foldersToList: [URL] = []
        var seenFolders = Set<String>()
        func enqueueFolder(_ folder: URL) {
            guard foldersToList.count < Self.maximumFolders else { return }
            if !splitSeasons.isEmpty,
               let folderSeason = MediaTitleParser.seasonNumber(ofFolderName: folder.lastPathComponent),
               splitSeasons.contains(folderSeason) {
                return
            }
            let key = Self.folderKey(folder)
            guard seenFolders.insert(key).inserted else { return }
            foldersToList.append(folder)
        }

        var splitSeasonFoldersToList: [(seasonNumber: Int, folderName: String, folderURL: URL)] = []
        var seenSplitSeasonFolders = Set<String>()
        func enqueueSplitSeasonFolder(seasonNumber: Int, folderName: String, folderURL: URL) {
            let key = Self.folderKey(folderURL)
            guard seenSplitSeasonFolders.insert(key).inserted else { return }
            splitSeasonFoldersToList.append((seasonNumber, folderName, folderURL))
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
            for sibling in seasonFolders {
                let target = sibling.url.isFileURL ? sibling.url.standardizedFileURL : WebDAVClient.directoryURL(sibling.url)
                if let seasonNumber = MediaTitleParser.seasonNumber(ofFolderName: sibling.name),
                   splitSeasons.contains(seasonNumber) {
                    enqueueSplitSeasonFolder(seasonNumber: seasonNumber, folderName: sibling.name, folderURL: target)
                } else if foldersToList.count < Self.maximumFolders {
                    enqueueFolder(target)
                }
            }
        }

        // Expand sibling films folders AND non-season subfolder units ONLY under verified series roots (D2.1, S1, A3).
        struct RawUnitFolder {
            let folderURL: URL
            let folderName: String
            let key: String
            let isWeakUnit: Bool
            let compositeTitle: String
            let compositeKey: String
            let roleWord: UnitRoleWord?
            let anchorTitle: String
            let anchorYear: Int?
        }
        var unitFoldersToList: [RawUnitFolder] = []
        var seenUnitFolders = Set<String>()
        var usedUnitKeys = Set<String>()

        func appendRawUnit(sibling: DiscoveredEntry, anchorTitle: String, anchorYear: Int?) {
            let target = sibling.url.isFileURL ? sibling.url.standardizedFileURL : WebDAVClient.directoryURL(sibling.url)
            let targetKey = Self.folderKey(target)
            guard seenUnitFolders.insert(targetKey).inserted else { return }
            guard let identity = MediaTitleParser.unitCompositeIdentity(
                enclosingTitle: anchorTitle,
                enclosingYear: anchorYear,
                subfolderName: sibling.name
            ) else { return }
            let rawTrimmed = MediaTitleParser.trimFolderName(sibling.name)
            let unitKey: String = {
                if usedUnitKeys.insert(identity.unitTitle).inserted { return identity.unitTitle }
                if usedUnitKeys.insert(rawTrimmed).inserted { return rawTrimmed }
                return "\(identity.unitTitle)#\(unitFoldersToList.count + 1)"
            }()
            unitFoldersToList.append(RawUnitFolder(
                folderURL: target,
                folderName: identity.unitTitle,
                key: unitKey,
                isWeakUnit: identity.isWeakUnit,
                compositeTitle: identity.compositeTitle,
                compositeKey: identity.compositeKey,
                roleWord: identity.roleWord,
                anchorTitle: anchorTitle,
                anchorYear: anchorYear
            ))
        }

        if isSeries {
            for root in verifiedSeriesRoots {
                guard !Task.isCancelled else { return DiscoveryResult() }
                guard let siblings = await listFolder(root) else { continue }
                let parsedRoot = MediaTitleParser.parse(name: root.lastPathComponent, isFolder: true)
                let anchorTitle = parsedRoot.title.trimmingCharacters(in: .whitespacesAndNewlines)
                let anchorYear = parsedRoot.year

                let filmFolders = siblings
                    .filter { $0.isDirectory && SeriesFilmRules.isFilmsFolderName($0.name) }
                    .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                for sibling in filmFolders where filmFoldersToList.count < Self.maximumFilmFolders {
                    let target = sibling.url.isFileURL ? sibling.url.standardizedFileURL : WebDAVClient.directoryURL(sibling.url)
                    enqueueFilmFolder(target)
                }

                // D2.1: direct subfolders that are NOT season, specials, films, ancillary, stop, or quality-only.
                let unitCandidates = siblings
                    .filter { $0.isDirectory && Self.isCandidateUnitFolderName($0.name, anchorTitle: anchorTitle) }
                    .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                for sibling in unitCandidates where unitFoldersToList.count < Self.maximumUnitFolders {
                    appendRawUnit(sibling: sibling, anchorTitle: anchorTitle, anchorYear: anchorYear)
                }

                // A3: specials/OVA/番外 folders under the series root are also tracked for side-story fallback
                // (used ONLY when the folder is episode-like and nothing matches in Season 0).
                let specialsCandidates = siblings
                    .filter { $0.isDirectory && UnitRoleWord.classify($0.name) == .specials }
                    .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                for sibling in specialsCandidates.prefix(4) {
                    appendRawUnit(sibling: sibling, anchorTitle: anchorTitle, anchorYear: anchorYear)
                }

                // 0.7.0: also locate split season folders directly under a verified series root (e.g. when season 1
                // files sit directly in the root folder rather than in a `Season 1/` subfolder).
                if !splitSeasons.isEmpty {
                    let splitSiblings = siblings
                        .filter { entry in
                            guard entry.isDirectory,
                                  let seasonNumber = MediaTitleParser.seasonNumber(ofFolderName: entry.name) else { return false }
                            return splitSeasons.contains(seasonNumber)
                        }
                        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                    for sibling in splitSiblings {
                        guard let seasonNumber = MediaTitleParser.seasonNumber(ofFolderName: sibling.name) else { continue }
                        let target = sibling.url.isFileURL ? sibling.url.standardizedFileURL : WebDAVClient.directoryURL(sibling.url)
                        enqueueSplitSeasonFolder(seasonNumber: seasonNumber, folderName: sibling.name, folderURL: target)
                    }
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
                let parsed = MediaTitleParser.parse(url: url)
                if isSeries, let season = parsed.season, splitSeasons.contains(season) { continue }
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

        struct RawUnitVideo {
            let url: URL
            let path: String
            let parsed: ParsedMediaTitle
        }
        var unitEntries: [(unit: RawUnitFolder, videos: [RawUnitVideo])] = []
        if isSeries && !unitFoldersToList.isEmpty {
            for unitFolder in unitFoldersToList {
                guard !Task.isCancelled else { return DiscoveryResult() }
                guard let entries = await listFolder(unitFolder.folderURL) else { continue }
                var videos: [RawUnitVideo] = []
                var seenUnitPaths = Set<String>()
                func collectVideo(_ entry: DiscoveredEntry) {
                    let url = entry.url
                    guard PlaylistStore.isMediaFile(url), !PlaylistStore.isAudioFile(url), !PlaylistStore.isPlaylistFile(url) else { return }
                    if !url.isFileURL { guard acceptsRemote(url) else { return } }
                    let path = Self.normalizedPath(for: url)
                    guard seenUnitPaths.insert(path).inserted else { return }
                    let parsed = MediaTitleParser.parse(url: url)
                    videos.append(RawUnitVideo(url: url, path: path, parsed: parsed))
                }
                for entry in entries where !entry.isDirectory {
                    collectVideo(entry)
                }
                // D2.1: descend one level through transparent wrappers (quality/release folders or season folders inside a sequel unit).
                let wrappers = entries.filter { entry in
                    guard entry.isDirectory else { return false }
                    let name = MediaTitleParser.trimFolderName(entry.name)
                    guard !name.isEmpty, !name.hasPrefix(".") else { return false }
                    return MediaTitleParser.isQualityOrReleaseOnlyFolder(name)
                        || MediaTitleParser.seasonNumber(ofFolderName: name) != nil
                }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                for wrapper in wrappers.prefix(4) {
                    guard !Task.isCancelled else { return DiscoveryResult() }
                    let target = wrapper.url.isFileURL ? wrapper.url.standardizedFileURL : WebDAVClient.directoryURL(wrapper.url)
                    guard let inner = await listFolder(target) else { continue }
                    for entry in inner where !entry.isDirectory {
                        collectVideo(entry)
                    }
                }
                if !videos.isEmpty {
                    unitEntries.append((unitFolder, videos))
                }
            }
        }

        struct RawSplitSeasonVideo {
            let url: URL
            let path: String
            let parsed: ParsedMediaTitle
        }
        var splitSeasonEntries: [(seasonNumber: Int, folderName: String, folderURL: URL, videos: [RawSplitSeasonVideo])] = []
        if isSeries && !splitSeasonFoldersToList.isEmpty {
            for splitFolder in splitSeasonFoldersToList {
                guard !Task.isCancelled else { return DiscoveryResult() }
                guard let entries = await listFolder(splitFolder.folderURL) else { continue }
                var videos: [RawSplitSeasonVideo] = []
                var seenSplitPaths = Set<String>()
                for entry in entries where !entry.isDirectory {
                    let url = entry.url
                    guard PlaylistStore.isMediaFile(url), !PlaylistStore.isAudioFile(url), !PlaylistStore.isPlaylistFile(url) else { continue }
                    if !url.isFileURL { guard acceptsRemote(url) else { continue } }
                    let path = Self.normalizedPath(for: url)
                    guard seenSplitPaths.insert(path).inserted else { continue }
                    let parsed = MediaTitleParser.parse(url: url)
                    guard Self.matches(parsed: parsed, searchKeys: searchKeys, isSeries: true),
                          parsed.kind != .special, parsed.season != 0 else { continue }
                    videos.append(RawSplitSeasonVideo(url: url, path: path, parsed: parsed))
                }
                if !videos.isEmpty {
                    splitSeasonEntries.append((splitFolder.seasonNumber, splitFolder.folderName, splitFolder.folderURL, videos))
                }
            }
        }

        let unitPaths = unitEntries.flatMap { $0.videos.map(\.path) }
        let splitSeasonPaths = splitSeasonEntries.flatMap { $0.videos.map(\.path) }
        guard (!candidates.isEmpty || !filmCandidates.isEmpty || !unitPaths.isEmpty || !splitSeasonPaths.isEmpty), !Task.isCancelled else { return DiscoveryResult() }
        let allPaths = Array(Set(candidates.map(\.path) + filmCandidates.map(\.path) + unitPaths + splitSeasonPaths))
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
                subtitleTrackCount: state?.subtitleTrackCount,
                chapterCount: state?.chapterCount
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
                subtitleTrackCount: state?.subtitleTrackCount,
                chapterCount: state?.chapterCount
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

        let seriesMedian = SeriesFilmMatcher.medianEpisodeDuration(
            files: existingFiles + episodeFiles,
            tmdbRuntimeMinutes: nil
        )
        let discoveredUnits: [TitleDetailDiscoveredUnit] = unitEntries.compactMap { item in
            let files: [TitleDetailFile] = item.videos.map { video in
                let state = states[video.path]
                let resolution: TitleDetailTechnicalFacts.Resolution? = {
                    guard let width = state?.videoWidth, let height = state?.videoHeight, width > 0, height > 0 else { return nil }
                    return .init(width: width, height: height)
                }()
                let ext = video.url.pathExtension.lowercased()
                let technical = TitleDetailTechnicalFacts(
                    container: ext.isEmpty ? nil : ext,
                    resolution: resolution,
                    audioTrackCount: state?.audioTrackCount,
                    subtitleTrackCount: state?.subtitleTrackCount,
                    chapterCount: state?.chapterCount
                )
                let title = video.url.deletingPathExtension().lastPathComponent
                let bareEpisode: Int? = {
                    if let ep = video.parsed.episode { return ep }
                    guard item.unit.isWeakUnit else { return nil }
                    return Self.bareDigitIndex(of: video.url)
                }()
                return TitleDetailFile(
                    id: TitleDetailFile.ephemeralID(for: video.url),
                    url: video.url,
                    title: title,
                    season: video.parsed.season,
                    seasonEnd: video.parsed.seasonEnd,
                    episode: bareEpisode,
                    episodeEnd: video.parsed.episodeEnd,
                    episodeTitle: video.parsed.episodeTitle,
                    isSpecial: video.parsed.kind == .special,
                    fractionalEpisode: video.parsed.fractionalEpisode,
                    specialTag: video.parsed.specialTag,
                    duration: state?.duration ?? 0,
                    resumePosition: state?.position ?? 0,
                    watched: state?.watched ?? false,
                    lastPlayed: state?.lastPlayed,
                    technical: technical
                )
            }.sorted(by: TitleDetailLocal.compareEpisodes)

            guard let classification = Self.classifyUnit(
                files: files,
                isWeakUnit: item.unit.isWeakUnit,
                seriesMedianEpisodeSeconds: seriesMedian
            ) else {
                return nil
            }
            // A3: specials/OVA folders only enter the side-story unit path when episode-like.
            if item.unit.roleWord == .specials, classification != .episodeLike {
                return nil
            }
            return TitleDetailDiscoveredUnit(
                key: item.unit.key,
                folderName: item.unit.folderName,
                folderURL: item.unit.folderURL,
                isWeakUnit: item.unit.isWeakUnit,
                compositeTitle: item.unit.compositeTitle,
                compositeKey: item.unit.compositeKey,
                anchorTitle: item.unit.anchorTitle,
                anchorYear: item.unit.anchorYear,
                roleWord: item.unit.roleWord,
                files: files,
                classification: classification
            )
        }

        let discoveredSplitUnits: [DiscoveredSplitSeasonUnit] = splitSeasonEntries.map { item in
            let files: [TitleDetailFile] = item.videos.map { video in
                let state = states[video.path]
                let resolution: TitleDetailTechnicalFacts.Resolution? = {
                    guard let width = state?.videoWidth, let height = state?.videoHeight, width > 0, height > 0 else { return nil }
                    return .init(width: width, height: height)
                }()
                let ext = video.url.pathExtension.lowercased()
                let technical = TitleDetailTechnicalFacts(
                    container: ext.isEmpty ? nil : ext,
                    resolution: resolution,
                    audioTrackCount: state?.audioTrackCount,
                    subtitleTrackCount: state?.subtitleTrackCount,
                    chapterCount: state?.chapterCount
                )
                let title = video.url.deletingPathExtension().lastPathComponent
                return TitleDetailFile(
                    id: TitleDetailFile.ephemeralID(for: video.url),
                    url: video.url,
                    title: title,
                    season: 1,
                    seasonEnd: nil,
                    episode: video.parsed.episode,
                    episodeEnd: video.parsed.episodeEnd,
                    episodeTitle: video.parsed.episodeTitle,
                    isSpecial: false,
                    fractionalEpisode: nil,
                    specialTag: nil,
                    duration: state?.duration ?? 0,
                    resumePosition: state?.position ?? 0,
                    watched: state?.watched ?? false,
                    lastPlayed: state?.lastPlayed,
                    technical: technical
                )
            }.sorted(by: TitleDetailLocal.compareEpisodes)
            return DiscoveredSplitSeasonUnit(
                seasonNumber: item.seasonNumber,
                folderName: item.folderName,
                folderURL: item.folderURL,
                files: files
            )
        }

        return DiscoveryResult(
            episodeFiles: episodeFiles,
            filmFiles: filmFiles,
            units: discoveredUnits,
            splitSeasonUnits: discoveredSplitUnits
        )
    }

    /// Isolated discovery for a split unit's own page (`K#sN`): reads ONLY the unit's own folder(s),
    /// never walks up to the enclosing series root, never expands sibling season/film/unit folders,
    /// and remaps every discovered file to season 1 (decision §1).
    private func discoverIsolatedSplitUnit(
        existingFiles: [TitleDetailFile],
        keys: Set<String>,
        unitScope: SeriesUnitScope
    ) async -> DiscoveryResult {
        guard !Task.isCancelled, !existingFiles.isEmpty else { return DiscoveryResult() }
        let anchorSearchKeys = Set([unitScope.anchorKey] + keys.map(SeriesUnitScope.anchorKey(of:)))
        guard !anchorSearchKeys.isEmpty else { return DiscoveryResult() }

        var foldersToList: [URL] = []
        var seenFolders = Set<String>()
        for file in existingFiles {
            for url in file.allURLs {
                guard foldersToList.count < Self.maximumFolders else { break }
                let folder: URL
                if url.isFileURL {
                    folder = url.standardizedFileURL.deletingLastPathComponent()
                } else if drives.owns(url) {
                    let parent = WebDAVClient.directoryURL(url.deletingLastPathComponent())
                    guard drives.owns(parent) else { continue }
                    folder = parent
                } else {
                    continue
                }
                let key = Self.folderKey(folder)
                if seenFolders.insert(key).inserted {
                    foldersToList.append(folder)
                }
            }
            if foldersToList.count >= Self.maximumFolders { break }
        }
        guard !foldersToList.isEmpty else { return DiscoveryResult() }

        var knownPaths = Set(existingFiles.flatMap { $0.allURLs.map { Self.normalizedPath(for: $0) } })
        var candidates: [(url: URL, path: String, parsed: ParsedMediaTitle)] = []
        for folder in foldersToList {
            guard !Task.isCancelled else { return DiscoveryResult() }
            guard let entries = await listFolder(folder) else { continue }
            let folderSeason = MediaTitleParser.seasonNumber(ofFolderName: folder.lastPathComponent)
            for entry in entries where !entry.isDirectory {
                let url = entry.url
                guard PlaylistStore.isMediaFile(url), !PlaylistStore.isAudioFile(url), !PlaylistStore.isPlaylistFile(url) else { continue }
                if !url.isFileURL { guard acceptsRemote(url) else { continue } }
                let path = Self.normalizedPath(for: url)
                guard knownPaths.insert(path).inserted else { continue }
                let parsed = MediaTitleParser.parse(url: url)
                guard parsed.kind != .special, parsed.season != 0 else { continue }
                guard Self.matches(parsed: parsed, searchKeys: anchorSearchKeys, isSeries: true) else { continue }
                let effectiveSeason = parsed.season ?? folderSeason
                guard effectiveSeason == unitScope.season else { continue }
                candidates.append((url, path, parsed))
            }
        }
        guard !candidates.isEmpty, !Task.isCancelled else { return DiscoveryResult() }
        let states = await readWatchStates(Array(Set(candidates.map(\.path))))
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
                subtitleTrackCount: state?.subtitleTrackCount,
                chapterCount: state?.chapterCount
            )
            let title = item.url.deletingPathExtension().lastPathComponent
            return TitleDetailFile(
                id: TitleDetailFile.ephemeralID(for: item.url),
                url: item.url,
                title: title,
                season: 1,
                seasonEnd: nil,
                episode: item.parsed.episode,
                episodeEnd: item.parsed.episodeEnd,
                episodeTitle: item.parsed.episodeTitle,
                isSpecial: false,
                fractionalEpisode: nil,
                specialTag: nil,
                duration: state?.duration ?? 0,
                resumePosition: state?.position ?? 0,
                watched: state?.watched ?? false,
                lastPlayed: state?.lastPlayed,
                technical: technical
            )
        }
        return DiscoveryResult(episodeFiles: episodeFiles)
    }

    // MARK: Subfolder unit helpers (D2.1, D2.2)

    /// True when a direct subfolder of a verified series root qualifies for D2.1 unit discovery.
    static func isCandidateUnitFolderName(_ rawName: String, anchorTitle: String) -> Bool {
        let trimmed = MediaTitleParser.trimFolderName(rawName)
        guard !trimmed.isEmpty, !trimmed.hasPrefix(".") else { return false }
        if let role = UnitRoleWord.classify(trimmed) {
            return role != .specials
        }
        if MediaTitleParser.seasonNumber(ofFolderName: trimmed) != nil { return false }
        if SeriesFilmRules.isFilmsFolderName(trimmed) { return false }
        if SeriesFilmRules.isAncillarySeriesSubfolderName(trimmed) { return false }
        if SeriesFilmRules.isStopContainerFolderName(trimmed) { return false }
        if MediaTitleParser.isQualityOrReleaseOnlyFolder(trimmed) { return false }
        if MediaTitleParser.weakUnitFolderLabel(trimmed) != nil { return true }
        let parsed = MediaTitleParser.parse(name: trimmed, isFolder: true)
        guard !parsed.title.isEmpty else { return false }
        if parsed.year != nil {
            // Only keep a year-tagged subfolder under a series root when it explicitly starts with the anchor title.
            let anchorKey = MediaTitleParser.titleKey(title: anchorTitle, year: nil)
            let subKey = MediaTitleParser.titleKey(title: parsed.title, year: nil)
            return !anchorKey.isEmpty && subKey.hasPrefix(anchorKey)
        }
        return true
    }

    /// D2.2 unit classification (decision wins over UI spec):
    /// - `filmLike`: 1 main video (others < 5 min or < 10% of main); OR 2–6 non-weak videos that are short
    ///   (median < 60% of series' median episode length, or < 15 min when unknown) or numbered parts / bare counters.
    /// - `episodeLike`: 2–6 videos with >= 2 quoted-ordinal files (when not ruled `.filmLike` by duration),
    ///   >= 3 numbered videos, or >= 2 numbered videos in a weak unit.
    static func classifyUnit(
        files: [TitleDetailFile],
        isWeakUnit: Bool,
        seriesMedianEpisodeSeconds: Double?
    ) -> TitleDetailUnitClassification? {
        guard !files.isEmpty else { return nil }
        if files.count == 1 { return .filmLike }

        // One main video plus tiny extras (< 5 min or < 10% of main duration).
        let knownDurations = files.map(\.duration).filter { $0 > 0 }.sorted()
        if knownDurations.count == files.count, let main = knownDurations.last, main >= 900 {
            let others = knownDurations.dropLast()
            if others.allSatisfy({ $0 < 300 || $0 < main * 0.10 }) {
                return .filmLike
            }
        }

        // 2–6 non-weak videos that are short (e.g. `静默星图的计算/` web series).
        if !isWeakUnit, (2...6).contains(files.count), !knownDurations.isEmpty {
            let mid = knownDurations.count / 2
            let median = knownDurations.count % 2 == 1
                ? knownDurations[mid]
                : (knownDurations[mid - 1] + knownDurations[mid]) / 2.0
            let shortLimit = seriesMedianEpisodeSeconds.map { $0 * 0.60 } ?? 900.0
            if median < shortLimit {
                return .filmLike
            }
        }

        // Two to six files containing quoted-ordinal names must not be misread as a film folder.
        if (2...6).contains(files.count),
           files.filter({ MediaTitleParser.hasQuotedListOrdinal($0.url.lastPathComponent) }).count >= 2 {
            return .episodeLike
        }

        // 2–6 non-weak videos that are numbered parts or bare counters without explicit episodes.
        if !isWeakUnit, (2...6).contains(files.count) {
            let explicitEpisodeCount = files.filter { $0.episode != nil || $0.season != nil }.count
            if explicitEpisodeCount == 0 {
                let partOrCounterCount = files.filter { file in
                    let parsed = MediaTitleParser.parse(name: file.url.lastPathComponent, isFolder: false)
                    return parsed.part != nil || Self.bareDigitIndex(of: file.url) != nil
                }.count
                if partOrCounterCount >= 2 {
                    return .filmLike
                }
            }
        }

        // Episode-like: >= 3 numbered videos, or >= 2 when unit name is weak (D1.4).
        let numberedCount = files.filter { file in
            file.episode != nil || file.season != nil || (isWeakUnit && Self.bareDigitIndex(of: file.url) != nil)
        }.count
        if numberedCount >= 3 || (isWeakUnit && numberedCount >= 2) {
            return .episodeLike
        }

        if files.count <= 6 {
            return .filmLike
        }
        return .episodeLike
    }

    private static func bareDigitIndex(of url: URL) -> Int? {
        let stem = url.deletingPathExtension().lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...3).contains(stem.count), stem.allSatisfy({ $0.isASCII && $0.isNumber }),
              let value = Int(stem), value >= 0 else {
            return nil
        }
        return value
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
    static func isUncontestedSeriesRoot(
        _ root: URL,
        siblings: [DiscoveredEntry],
        seriesBaseKeys: Set<String>,
        rootName: String? = nil
    ) -> Bool {
        let effectiveRootName = rootName ?? root.lastPathComponent
        let rootBase = SeriesFilmRules.baseKey(of: MediaTitleParser.parse(name: effectiveRootName, isFolder: true).titleKey)
        let allowedBaseKeys: Set<String> = rootBase.isEmpty ? seriesBaseKeys : seriesBaseKeys.union([rootBase])
        for entry in siblings {
            let trimmed = entry.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix(".") else { continue }
            if entry.isDirectory {
                if MediaTitleParser.seasonNumber(ofFolderName: trimmed) != nil { continue }
                if SeriesFilmRules.isFilmsFolderName(trimmed) { continue }
                if SeriesFilmRules.isAncillarySeriesSubfolderName(trimmed) { continue }
                if MediaTitleParser.weakUnitFolderLabel(trimmed) != nil { continue }
                if MediaTitleParser.isQualityOrReleaseOnlyFolder(trimmed) { continue }
                let folderBase = SeriesFilmRules.baseKey(of: MediaTitleParser.parse(name: trimmed, isFolder: true).titleKey)
                if folderBase.isEmpty || allowedBaseKeys.contains(folderBase) { continue }
                return false
            } else {
                let url = entry.url
                let nameURL = URL(fileURLWithPath: trimmed)
                let isVideoFile = (PlaylistStore.isMediaFile(url) && !PlaylistStore.isAudioFile(url) && !PlaylistStore.isPlaylistFile(url))
                    || (PlaylistStore.isMediaFile(nameURL) && !PlaylistStore.isAudioFile(nameURL) && !PlaylistStore.isPlaylistFile(nameURL))
                guard isVideoFile else { continue }
                let parsed: ParsedMediaTitle = {
                    if url.isFileURL || url.lastPathComponent == entry.name { return MediaTitleParser.parse(url: url) }
                    return MediaTitleParser.parse(name: entry.name, isFolder: false, parents: [effectiveRootName])
                }()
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
