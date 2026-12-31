import Foundation

/// Reads just one title and its identified files over a separate library connection so page assembly can run off the main actor.
public struct TitleDetailLocalReader: Sendable {
    private let databaseURL: URL
    let fileExists: @Sendable (URL) -> Bool
    private let acceptsRemote: @Sendable (URL) -> Bool
    private let drives: any RemoteDriveResolving

    struct SplitUnitArtwork: Sendable, Equatable {
        let source: String
        let provider: String?
        let providerID: String?
        let userLocked: Bool
        let matchedTitle: String?
        let matchedYear: Int?
        let contentMedia: String?
    }

    struct RawRead: Sendable {
        let local: TitleDetailLocal
        let rawFiles: [TitleDetailFile]
        let rawFilms: [TitleDetailMemberFilm]
        let placementsByPath: [String: MediaPlacementRecord]
        let preferredFileID: Int64?
        let seriesKeys: Set<String>
        let seriesTitles: [String]
        let splitUnitScope: SeriesUnitScope?
        let unitDecisionsBySeason: [Int: SeriesUnitDecision]
        let splitUnitFiles: [Int: [TitleDetailFile]]
        let splitUnitArtwork: [String: SplitUnitArtwork]
        let splitUnitPosterFiles: [String: URL]
        let isUserLocked: Bool
    }

    public init(databaseURL: URL,
                fileExists: @escaping @Sendable (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) },
                acceptsRemote: @escaping @Sendable (URL) -> Bool = { RemoteDriveRegistry.live.owns($0) },
                drives: any RemoteDriveResolving = RemoteDriveRegistry.live) {
        self.databaseURL = databaseURL
        self.fileExists = fileExists
        self.acceptsRemote = acceptsRemote
        self.drives = drives
    }

    public func read(title: HomeTitle, posterFile: URL?) -> TitleDetailLocal {
        readWithRawFiles(title: title, posterFile: posterFile).local
    }

    /// Reads a collection's stored local rows for `TitleStillService`, checking each candidate
    /// file strictly inside `StillLocalIOPool` (counted per volume, returning promptly on timeout
    /// or cancellation). When a volume does not answer, its files are assumed present from the
    /// stored rows so the collection's stored match and picture remain usable, and `uncertain` is true.
    func readCollectionForStill(
        title: HomeTitle,
        pool: StillLocalIOPool = .shared
    ) async -> (local: TitleDetailLocal, uncertain: Bool, unreachableURLs: Set<URL>)? {
        guard !Task.isCancelled else { return nil }
        var urls: [URL] = []
        var seen = Set<URL>()
        for member in title.memberFilms {
            for item in member.title.items where item.url.isFileURL && !LibraryItem(url: item.url).isAudio {
                if seen.insert(item.url).inserted { urls.append(item.url) }
            }
        }
        let check = self.fileExists
        var availability: [URL: Bool] = [:]
        var unreachableURLs = Set<URL>()
        var deadVolumes = Set<String>()
        var uncertain = false
        for url in urls {
            guard !Task.isCancelled else { return nil }
            let volume = await pool.volumeKey(for: url)
            if deadVolumes.contains(volume) {
                availability[url] = true
                unreachableURLs.insert(url)
                uncertain = true
                continue
            }
            if let exists = await pool.read(at: url, { check(url) }) {
                availability[url] = exists
            } else {
                guard !Task.isCancelled else { return nil }
                deadVolumes.insert(volume)
                availability[url] = true
                unreachableURLs.insert(url)
                uncertain = true
            }
        }
        guard !Task.isCancelled else { return nil }
        let resolved = availability
        let dbURL = databaseURL
        let acceptsRemote = self.acceptsRemote
        let drives = self.drives
        let work = Task.detached(priority: .userInitiated) {
            let precomputed = TitleDetailLocalReader(
                databaseURL: dbURL,
                fileExists: { url in resolved[url] ?? false },
                acceptsRemote: acceptsRemote,
                drives: drives
            )
            return precomputed.readWithRawFiles(title: title, posterFile: nil).local
        }
        let local = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        guard !Task.isCancelled else { return nil }
        return (local, uncertain, unreachableURLs)
    }

    func readWithRawFiles(
        title: HomeTitle,
        posterFile: URL?,
        filmPosterFiles: [String: URL] = [:],
        splitUnitPosterFiles: [String: URL] = [:],
        splitUnitPosterLookup: (@Sendable (String) -> URL?)? = nil
    ) -> RawRead {
        if let unitScope = SeriesUnitScope.parse(title.key) {
            return readSplitUnitWithRawFiles(
                title: title,
                unitScope: unitScope,
                posterFile: posterFile
            )
        }
        let keys = Set(title.memberKeys + [title.key])
        let suffix = HomeModelBuilder.filmKeySuffix
        // A film can acquire the wall's collision suffix after it has already been identified.
        let searchKeys = keys.union(keys.filter { $0.hasSuffix(suffix) }.map { String($0.dropLast(suffix.count)) })
        let homeIDs = Set(title.mediaIDs)
        let positiveHomeIDs = title.mediaIDs.filter { $0 > 0 }
        let isNetworkTitle = HomeModelBuilder.isNetworkKey(title.key)
        let allowedNetworkURLs: Set<URL> = {
            guard isNetworkTitle else { return [] }
            return Set(title.items.map(\.url).filter(Self.isAllowedWebVideoURL))
        }()
        let isSeries = title.kind == .series && !isNetworkTitle && !title.isCollection
        let isCollection = title.isCollection && !isNetworkTitle && !title.memberFilms.isEmpty
        let unitDecisionsBySeason = isSeries ? readUnitDecisions(anchorKeys: Array(searchKeys)) : [:]
        let splitDecisionsBySeason = unitDecisionsBySeason.filter { $0.value.isSplit }
        let titleArtworkByKey = isNetworkTitle ? [:] : readArtworkByKeys(Array(searchKeys))
        let splitArtworkByKey = splitDecisionsBySeason.isEmpty
            ? [:]
            : readArtworkByKeys(splitDecisionsBySeason.values.map(\.unitKey))

        let entries = rows(ids: positiveHomeIDs.sorted(), keys: searchKeys.sorted())?.compactMap { row -> Entry? in
            guard let entry = Entry(row: row, fileExists: fileExists) else { return nil }
            guard homeIDs.contains(entry.file.id) || (!isNetworkTitle && searchKeys.contains(entry.key) && entry.belongsTo(isSeries: isSeries)) else { return nil }
            return accepts(entry.file.url, allowingNetworkURLs: allowedNetworkURLs) ? entry : nil
        }
        let allCandidateFiles: [(file: TitleDetailFile, unitSeason: Int?)] = {
            if let entries {
                return entries.map { ($0.file, $0.effectiveUnitSeason) }
            }
            return title.items.filter { accepts($0.url, allowingNetworkURLs: allowedNetworkURLs) }.map { item in
                let parsed = Self.parse(item.url)
                let isSpecial = item.season == 0 || (item.season == nil && parsed.kind == .special)
                let file = TitleDetailFile(id: item.id, url: item.url, title: item.title, season: item.season, seasonEnd: parsed.seasonEnd,
                                           episode: item.episode, episodeEnd: parsed.episodeEnd, episodeTitle: parsed.episodeTitle,
                                           isSpecial: isSpecial,
                                           fractionalEpisode: isSpecial && item.episode == nil ? parsed.fractionalEpisode : nil,
                                           specialTag: isSpecial ? parsed.specialTag : nil,
                                           duration: item.duration, resumePosition: item.resumePosition, watched: item.watched,
                                           lastPlayed: item.lastPlayed, technical: .init(container: Self.text(item.url.pathExtension.lowercased())))
                let unitSeason: Int? = isSpecial ? nil : (parsed.season.flatMap { $0 > 0 ? $0 : nil } ?? Self.folderSeason(of: item.url) ?? item.season)
                return (file, unitSeason)
            }
        }()

        let kind: TitleDetailKind
        if isSeries {
            kind = .series
        } else if isCollection {
            kind = .film
        } else if isNetworkTitle {
            kind = .other
        } else {
            let lockedMovie = (entries?.contains { $0.userLocked && $0.contentMedia == "movie" } == true)
                || titleArtworkByKey.values.contains { $0.userLocked && $0.contentMedia == "movie" }
            let isFilm = lockedMovie || (entries?.contains { $0.kind == .movie } ?? (title.guess == .film || title.guess == .anime))
            kind = isFilm ? .film : .other
        }
        let lockedMatchedTitle = entries?.first(where: { $0.userLocked && $0.matchedTitle != nil })?.matchedTitle
            ?? titleArtworkByKey[title.key].flatMap { $0.userLocked ? $0.matchedTitle : nil }
            ?? titleArtworkByKey.values.first(where: { $0.userLocked && $0.matchedTitle != nil })?.matchedTitle
        let resolvedDisplayTitle = lockedMatchedTitle ?? title.displayTitle
        let resolvedYear = entries?.first(where: { $0.userLocked && $0.matchedYear != nil })?.matchedYear
            ?? titleArtworkByKey[title.key].flatMap { $0.userLocked ? $0.matchedYear : nil }
            ?? titleArtworkByKey.values.first(where: { $0.userLocked && $0.matchedYear != nil })?.matchedYear
            ?? title.year
        let isTitleUserLocked = (entries?.contains(where: \.userLocked) == true)
            || titleArtworkByKey.values.contains(where: \.userLocked)
        let seriesTitles = [resolvedDisplayTitle, title.displayTitle].filter { !$0.isEmpty }

        var placementsByPath: [String: MediaPlacementRecord] = [:]
        var rawFilms: [TitleDetailMemberFilm] = []
        if isSeries || isCollection {
            var pathsToQuery = Set<String>()
            for candidate in allCandidateFiles {
                for url in candidate.file.allURLs {
                    if let p = MediaLibrary.placementPath(for: url, drives: drives) { pathsToQuery.insert(p) }
                }
            }
            for member in title.memberFilms {
                for item in member.title.items {
                    if let p = MediaLibrary.placementPath(for: item.url, drives: drives) { pathsToQuery.insert(p) }
                }
            }
            placementsByPath = readPlacements(paths: Array(pathsToQuery), seriesKeys: isSeries ? Array(searchKeys) : [])
            rawFilms = readMemberFilms(
                title.memberFilms,
                filmPosterFiles: filmPosterFiles,
                placementsByPath: placementsByPath,
                seriesTitles: isSeries ? seriesTitles : [],
                isCollection: isCollection
            )
        }

        // Exclude split-season files from predecessor K's episodes (unless manually placed onto K) and collect them
        // remapped to season 1 for surfacing as `.related` units on K's page (decision §1).
        var rawEpisodeFiles: [TitleDetailFile] = []
        var splitUnitFiles: [Int: [TitleDetailFile]] = [:]
        for candidate in allCandidateFiles {
            if isSeries,
               !splitDecisionsBySeason.isEmpty,
               let unitSeason = candidate.unitSeason,
               splitDecisionsBySeason[unitSeason] != nil {
                let placement = candidate.file.allURLs.lazy
                    .compactMap { MediaLibrary.placementPath(for: $0, drives: drives).flatMap { placementsByPath[$0] } }
                    .first
                if let placement {
                    if placement.role == .standalone {
                        continue
                    }
                    if let targetSeries = placement.seriesKey, searchKeys.contains(targetSeries) {
                        rawEpisodeFiles.append(candidate.file)
                        continue
                    }
                }
                let remapped = candidate.file.updating(season: .some(1), seasonEnd: .some(nil))
                splitUnitFiles[unitSeason, default: []].append(remapped)
            } else {
                rawEpisodeFiles.append(candidate.file)
            }
        }

        let applied: (episodes: [TitleDetailFile], films: [TitleDetailMemberFilm])
        if isSeries {
            applied = Self.applyPlacements(
                episodeFiles: rawEpisodeFiles,
                memberFilms: rawFilms,
                discoveredFilmFiles: [],
                placementsByPath: placementsByPath,
                seriesKeys: searchKeys,
                seriesTitles: seriesTitles,
                drives: drives
            )
        } else if isCollection {
            applied = (rawEpisodeFiles, rawFilms)
        } else {
            applied = (rawEpisodeFiles, [])
        }

        // A split unit's poster file: the caller's published files first, then the store's ready row for the unit key.
        var unitPosterFiles = splitUnitPosterFiles
        if let splitUnitPosterLookup {
            for decision in splitDecisionsBySeason.values where unitPosterFiles[decision.unitKey] == nil {
                if let url = splitUnitPosterLookup(decision.unitKey) { unitPosterFiles[decision.unitKey] = url }
            }
        }
        let splitRelatedSeries: [TitleDetailRelatedSeries] = isSeries
            ? Self.buildSplitRelatedSeries(
                decisions: splitDecisionsBySeason,
                filesBySeason: splitUnitFiles,
                folderInfoBySeason: [:],
                artworkByKey: splitArtworkByKey,
                posterFiles: unitPosterFiles,
                anchorTitle: resolvedDisplayTitle
            )
            : []

        // The wall tile plays its resume item; the page's Continue follows it when that file is still listed.
        let preferredFileID = applied.episodes.contains { $0.id == title.resumeItem.id }
            ? title.resumeItem.id
            : (applied.episodes.first(where: \.isResumable)?.id ?? applied.episodes.first?.id)
        let local = TitleDetailLocal(
            titleKey: title.key,
            displayTitle: isCollection ? (title.collectionName ?? title.displayTitle) : resolvedDisplayTitle,
            year: resolvedYear,
            kind: kind,
            posterFile: posterFile,
            files: applied.episodes,
            preferredFileID: preferredFileID,
            matchedTitle: lockedMatchedTitle,
            films: applied.films,
            initialFilmKey: title.resumesMemberFilmKey,
            relatedSeries: splitRelatedSeries,
            isUserLocked: isTitleUserLocked,
            splitUnitScope: nil,
            unitDecisionsBySeason: unitDecisionsBySeason,
            isCollection: isCollection,
            collectionID: isCollection ? title.collectionID : nil,
            collectionName: isCollection ? (title.collectionName ?? title.displayTitle) : nil,
            fileExists: fileExists
        )
        return RawRead(
            local: local,
            rawFiles: rawEpisodeFiles,
            rawFilms: rawFilms,
            placementsByPath: placementsByPath,
            preferredFileID: preferredFileID,
            seriesKeys: searchKeys,
            seriesTitles: seriesTitles,
            splitUnitScope: nil,
            unitDecisionsBySeason: unitDecisionsBySeason,
            splitUnitFiles: splitUnitFiles,
            splitUnitArtwork: splitArtworkByKey,
            splitUnitPosterFiles: unitPosterFiles,
            isUserLocked: isTitleUserLocked
        )
    }

    private func readSplitUnitWithRawFiles(
        title: HomeTitle,
        unitScope: SeriesUnitScope,
        posterFile: URL?
    ) -> RawRead {
        let anchorKeys = Set([unitScope.anchorKey] + title.memberKeys.map(SeriesUnitScope.anchorKey(of:)))
        let anchorBaseKeys = Set(anchorKeys.map(SeriesFilmRules.baseKey(of:))).filter { !$0.isEmpty }
        let homeIDs = Set(title.mediaIDs)
        let positiveHomeIDs = title.mediaIDs.filter { $0 > 0 }
        let unitDecisions = readUnitDecisions(anchorKeys: Array(anchorKeys))
        let unitDecision = unitDecisions[unitScope.season]
        let unitArtwork = readArtworkByKeys([unitScope.unitKey])[unitScope.unitKey]

        func matchesAnchor(_ key: String) -> Bool {
            if anchorKeys.contains(key) { return true }
            if !key.contains("|"), !SeriesUnitScope.isUnitKey(key) {
                return anchorBaseKeys.contains(SeriesFilmRules.baseKey(of: key))
            }
            return false
        }

        let dbEntries = rows(
            ids: positiveHomeIDs.sorted(),
            keys: anchorKeys.sorted(),
            splitUnitSeason: unitScope.season
        )?.compactMap { row -> Entry? in
            guard let entry = Entry(row: row, fileExists: fileExists) else { return nil }
            guard accepts(entry.file.url) else { return nil }
            let keyMatches = homeIDs.contains(entry.file.id) || (matchesAnchor(entry.key) && entry.belongsTo(isSeries: true))
            guard keyMatches else { return nil }
            guard !entry.file.isSpecialGroupMember else { return nil }
            if let unitSeason = entry.effectiveUnitSeason {
                guard unitSeason == unitScope.season else { return nil }
            } else {
                guard homeIDs.contains(entry.file.id) else { return nil }
            }
            return entry
        }

        var rawEpisodeFiles: [TitleDetailFile] = []
        var seenPaths = Set<String>()
        if let dbEntries {
            for entry in dbEntries {
                let path = TitleDetailFolderDiscoverer.normalizedPath(for: entry.file.url)
                guard seenPaths.insert(path).inserted else { continue }
                rawEpisodeFiles.append(entry.file.updating(season: .some(1), seasonEnd: .some(nil)))
            }
            // Supplement unplayed ephemeral items (e.g. opened via "打开单独页面" before any episode was played).
            for item in title.items where item.id < 0 && accepts(item.url) {
                let path = TitleDetailFolderDiscoverer.normalizedPath(for: item.url)
                guard seenPaths.insert(path).inserted else { continue }
                let parsed = Self.parse(item.url)
                rawEpisodeFiles.append(TitleDetailFile(
                    id: item.id,
                    url: item.url,
                    title: item.title,
                    season: 1,
                    seasonEnd: nil,
                    episode: item.episode ?? parsed.episode,
                    episodeEnd: parsed.episodeEnd,
                    episodeTitle: parsed.episodeTitle,
                    isSpecial: false,
                    duration: item.duration,
                    resumePosition: item.resumePosition,
                    watched: item.watched,
                    lastPlayed: item.lastPlayed,
                    technical: .init(container: Self.text(item.url.pathExtension.lowercased()))
                ))
            }
        } else {
            for item in title.items where accepts(item.url) {
                let parsed = Self.parse(item.url)
                rawEpisodeFiles.append(TitleDetailFile(
                    id: item.id,
                    url: item.url,
                    title: item.title,
                    season: 1,
                    seasonEnd: nil,
                    episode: item.episode ?? parsed.episode,
                    episodeEnd: parsed.episodeEnd,
                    episodeTitle: parsed.episodeTitle,
                    isSpecial: false,
                    duration: item.duration,
                    resumePosition: item.resumePosition,
                    watched: item.watched,
                    lastPlayed: item.lastPlayed,
                    technical: .init(container: Self.text(item.url.pathExtension.lowercased()))
                ))
            }
        }

        let pathsToQuery = Array(Set(rawEpisodeFiles.flatMap { file in
            file.allURLs.compactMap { MediaLibrary.placementPath(for: $0, drives: drives) }
        }))
        let placementsByPath = readPlacements(paths: pathsToQuery, seriesKeys: [unitScope.unitKey])
        let filteredEpisodes: [TitleDetailFile] = rawEpisodeFiles.filter { file in
            guard let placement = file.allURLs.lazy
                .compactMap({ MediaLibrary.placementPath(for: $0, drives: drives).flatMap { placementsByPath[$0] } })
                .first else {
                return true
            }
            if placement.role == .standalone { return false }
            if let targetSeries = placement.seriesKey, !targetSeries.isEmpty, targetSeries != unitScope.unitKey {
                return false
            }
            return true
        }

        let isUnitLocked = (unitArtwork?.userLocked == true) || (unitDecision?.userLocked == true)
        let lockedMatchedTitle = (unitArtwork?.userLocked == true ? unitArtwork?.matchedTitle : nil)
            ?? (unitDecision?.userLocked == true ? unitDecision?.matchedTitle : nil)
        let resolvedDisplayTitle = unitArtwork?.matchedTitle
            ?? (unitDecision?.isSplit == true ? unitDecision?.matchedTitle : nil)
            ?? title.displayTitle
        let resolvedYear = unitArtwork?.matchedYear
            ?? (unitDecision?.isSplit == true ? unitDecision?.matchedYear : nil)
            ?? title.year
        let preferredFileID = filteredEpisodes.contains { $0.id == title.resumeItem.id }
            ? title.resumeItem.id
            : (filteredEpisodes.first(where: \.isResumable)?.id ?? filteredEpisodes.first?.id)
        let scopedDecisions = unitDecision.map { [$0.season: $0] } ?? [:]
        let local = TitleDetailLocal(
            titleKey: title.key,
            displayTitle: resolvedDisplayTitle,
            year: resolvedYear,
            kind: .series,
            posterFile: posterFile,
            files: filteredEpisodes,
            preferredFileID: preferredFileID,
            matchedTitle: lockedMatchedTitle,
            films: [],
            initialFilmKey: nil,
            relatedSeries: [],
            isUserLocked: isUnitLocked,
            splitUnitScope: unitScope,
            unitDecisionsBySeason: scopedDecisions,
            fileExists: fileExists
        )
        return RawRead(
            local: local,
            rawFiles: filteredEpisodes,
            rawFilms: [],
            placementsByPath: placementsByPath,
            preferredFileID: preferredFileID,
            seriesKeys: Set([unitScope.unitKey]),
            seriesTitles: [resolvedDisplayTitle, title.displayTitle].filter { !$0.isEmpty },
            splitUnitScope: unitScope,
            unitDecisionsBySeason: scopedDecisions,
            splitUnitFiles: [:],
            splitUnitArtwork: unitArtwork.map { [unitScope.unitKey: $0] } ?? [:],
            splitUnitPosterFiles: [:],
            isUserLocked: isUnitLocked
        )
    }

    static func buildSplitRelatedSeries(
        decisions: [Int: SeriesUnitDecision],
        filesBySeason: [Int: [TitleDetailFile]],
        folderInfoBySeason: [Int: (folderName: String, folderURL: URL)],
        artworkByKey: [String: SplitUnitArtwork],
        posterFiles: [String: URL],
        anchorTitle: String
    ) -> [TitleDetailRelatedSeries] {
        var result: [TitleDetailRelatedSeries] = []
        for season in decisions.keys.sorted() {
            guard let decision = decisions[season], decision.isSplit,
                  let files = filesBySeason[season], !files.isEmpty else { continue }
            let unitKey = decision.unitKey
            let art = artworkByKey[unitKey]
            let activeOnlineArt = (art?.userLocked == true || art?.source == ArtworkSource.online.rawValue) ? art : nil
            let provider = activeOnlineArt?.provider ?? decision.provider
            let providerID = activeOnlineArt?.providerID ?? decision.providerID
            let contentMedia: TMDBMediaType? = activeOnlineArt?.contentMedia.flatMap(TMDBMediaType.init(rawValue:)) ?? decision.media ?? .tv
            let matchedTitle = art?.matchedTitle ?? decision.matchedTitle
            let matchedYear = art?.matchedYear ?? decision.matchedYear
            let isLocked = (art?.userLocked == true) || decision.userLocked
            let inferredURL = folderInfoBySeason[season]?.folderURL ?? files.first?.url.deletingLastPathComponent()
            let inferredName: String = {
                if let explicit = folderInfoBySeason[season]?.folderName, !explicit.isEmpty { return explicit }
                if let name = inferredURL?.lastPathComponent, !name.isEmpty, name != "/" { return name }
                return TitleDetailText.season(season)
            }()
            let compositeTitle = anchorTitle.isEmpty ? inferredName : "\(anchorTitle) \(season)"
            let isTMDB = provider == ArtworkService.tmdb.rawValue && contentMedia != .movie
            result.append(TitleDetailRelatedSeries(
                key: unitKey,
                folderName: inferredName,
                compositeKey: unitKey,
                compositeTitle: compositeTitle,
                provider: provider,
                providerID: providerID,
                contentMedia: contentMedia,
                tmdbSeriesID: isTMDB ? providerID : nil,
                matchedTitle: matchedTitle,
                matchedYear: matchedYear,
                isUserLocked: isLocked,
                posterFile: posterFiles[unitKey],
                folderURL: inferredURL,
                episodes: files,
                splitUnitScope: decision.scope
            ))
        }
        return result
    }

    /// Reads `media_placement` rows for additional discovered paths (catches `.standalone` / `.episode` / `.special` /
    /// `.film` overrides on unplayed files discovered from folders).
    func readPlacements(paths: [String], seriesKeys: [String] = []) -> [String: MediaPlacementRecord] {
        guard !paths.isEmpty || !seriesKeys.isEmpty,
              let database = try? SQLiteDatabase(path: databaseURL.path, readOnly: true),
              database.tableExists("media_placement") else { return [:] }
        var rows: [[String: SQLiteValue]] = []
        do {
            // Keep path and series batches on the same read-only snapshot during concurrent placement edits.
            try database.execute("BEGIN DEFERRED TRANSACTION")
            defer { try? database.execute("ROLLBACK") }
            let uniquePaths = Array(Set(paths)).sorted()
            for start in stride(from: 0, to: uniquePaths.count, by: 500) {
                rows += try ArtworkStore.placementRows(forPaths: uniquePaths[start..<min(start + 500, uniquePaths.count)], in: database)
            }
            let uniqueKeys = Array(Set(seriesKeys)).sorted()
            for start in stride(from: 0, to: uniqueKeys.count, by: 500) {
                let batch = uniqueKeys[start..<min(start + 500, uniqueKeys.count)]
                let marks = Array(repeating: "?", count: batch.count).joined(separator: ",")
                rows += try database.query("SELECT path, role, series_key, tmdb_ref, updated_at FROM media_placement WHERE series_key IN (\(marks))",
                                           batch.map(SQLiteValue.text))
            }
        } catch { return [:] }
        var result: [String: MediaPlacementRecord] = [:]
        for row in rows {
            guard let path = row["path"]?.stringValue,
                  let roleRaw = row["role"]?.stringValue,
                  let role = MediaPlacementRole(rawValue: roleRaw) else { continue }
            let seriesKey = Self.text(row["series_key"]?.stringValue)
            let tmdbRef = Self.text(row["tmdb_ref"]?.stringValue)
            let updatedAt = row["updated_at"]?.doubleValue ?? 0
            result[row["requested_path"]?.stringValue ?? path] = MediaPlacementRecord(
                path: path,
                role: role,
                seriesKey: seriesKey,
                tmdbRef: tmdbRef,
                updatedAt: Date(timeIntervalSince1970: updatedAt)
            )
        }
        return result
    }

    /// Applies manual `media_placement` overrides uniformly to both DB-known files and folder-discovered files
    /// (Decisions 4, 8, 10; UI spec: `正片` sends a row to its folder's season, else to `未编号`).
    static func applyPlacements(
        episodeFiles: [TitleDetailFile],
        memberFilms: [TitleDetailMemberFilm],
        discoveredFilmFiles: [TitleDetailFile],
        placementsByPath: [String: MediaPlacementRecord],
        seriesKeys: Set<String>,
        seriesTitles: [String],
        drives: any RemoteDriveResolving = RemoteDriveRegistry.live
    ) -> (episodes: [TitleDetailFile], films: [TitleDetailMemberFilm]) {
        func pathKey(for url: URL) -> String {
            MediaLibrary.placementPath(for: url, drives: drives) ?? TitleDetailFolderDiscoverer.normalizedPath(for: url)
        }

        func placement(for file: TitleDetailFile) -> MediaPlacementRecord? {
            for url in file.allURLs {
                if let p = MediaLibrary.placementPath(for: url, drives: drives), let record = placementsByPath[p] {
                    return record
                }
            }
            return file.manualPlacement
        }

        func belongsToThisSeries(_ record: MediaPlacementRecord) -> Bool {
            guard let target = record.seriesKey, !target.isEmpty else { return true }
            return seriesKeys.contains(target)
        }

        func validTMDBID(_ ref: String?) -> String? {
            guard let ref, TMDBClient.validDetailProviderID(ref) else { return nil }
            return ref
        }

        func episodeFileFromManual(_ file: TitleDetailFile, record: MediaPlacementRecord) -> TitleDetailFile {
            let parentName = file.url.deletingLastPathComponent().lastPathComponent
            let folderSeason = MediaTitleParser.seasonNumber(ofFolderName: parentName)
            let targetSeason: Int? = (folderSeason != nil && folderSeason! > 0) ? folderSeason : nil
            return file.updating(
                season: .some(targetSeason),
                seasonEnd: .some(nil),
                episode: file.isSpecialGroupMember ? .some(nil) : nil,
                episodeEnd: file.isSpecialGroupMember ? .some(nil) : nil,
                isSpecial: false,
                fractionalEpisode: .some(nil),
                placementNote: .some(.manual),
                manualPlacement: .some(record)
            )
        }

        func specialFileFromManual(_ file: TitleDetailFile, record: MediaPlacementRecord, wasAutoSpecial: Bool) -> TitleDetailFile {
            // If it was already auto-special and the placement row only pins a TMDB special match (`tmdbRef != nil`),
            // keep `placementNote = nil` so the row does not display a spurious "手动归类" badge.
            let note: TitleDetailPlacementNote? = (wasAutoSpecial && record.tmdbRef != nil) ? nil : .manual
            let keepEpisode = wasAutoSpecial
            return file.updating(
                season: .some(0),
                seasonEnd: .some(nil),
                episode: keepEpisode ? nil : .some(nil),
                episodeEnd: keepEpisode ? nil : .some(nil),
                isSpecial: true,
                placementNote: .some(note),
                manualPlacement: .some(record)
            )
        }

        var resultEpisodes: [TitleDetailFile] = []
        var seenEpisodePaths = Set<String>()
        var promotedManualFilms: [TitleDetailMemberFilm] = []

        // A. Process episodeFiles (DB + discovered episode files).
        for file in episodeFiles {
            let key = pathKey(for: file.url)
            if let record = placement(for: file) {
                switch record.role {
                case .standalone:
                    continue
                case .film:
                    guard belongsToThisSeries(record) else { continue }
                    let lockedID = validTMDBID(record.tmdbRef)
                    let updatedFile = file.updating(
                        season: .some(nil),
                        seasonEnd: .some(nil),
                        episode: .some(nil),
                        episodeEnd: .some(nil),
                        isSpecial: false,
                        fractionalEpisode: .some(nil),
                        placementNote: .some(.manual),
                        manualPlacement: .some(record)
                    )
                    promotedManualFilms.append(TitleDetailMemberFilm(
                        id: "film-manual:\(record.path)",
                        file: updatedFile,
                        lockedTMDBMovieID: lockedID,
                        isUserLocked: lockedID != nil,
                        manualPlacement: record,
                        placementNote: .manual,
                        descriptor: SeriesFilmRules.parseFilmDescriptor(from: file.url, seriesTitles: seriesTitles)
                    ))
                case .special:
                    guard belongsToThisSeries(record) else { continue }
                    if seenEpisodePaths.insert(key).inserted {
                        resultEpisodes.append(specialFileFromManual(file, record: record, wasAutoSpecial: file.isSpecialGroupMember))
                    }
                case .episode:
                    guard belongsToThisSeries(record) else { continue }
                    if seenEpisodePaths.insert(key).inserted {
                        resultEpisodes.append(episodeFileFromManual(file, record: record))
                    }
                }
            } else {
                if seenEpisodePaths.insert(key).inserted {
                    resultEpisodes.append(file)
                }
            }
        }

        // B. Process Home member films (deduplicated by canonical path; hand-matched Home films win).
        var resultFilms: [TitleDetailMemberFilm] = []
        var seenFilmPaths = Set<String>()

        for film in memberFilms {
            let record = placement(for: film.file) ?? film.manualPlacement
            let allPaths = film.allURLs.map(pathKey(for:))
            if let record {
                switch record.role {
                case .standalone:
                    for p in allPaths { seenFilmPaths.insert(p) }
                    continue
                case .episode:
                    for p in allPaths { seenFilmPaths.insert(p) }
                    guard belongsToThisSeries(record) else { continue }
                    let key = pathKey(for: film.file.url)
                    if seenEpisodePaths.insert(key).inserted {
                        resultEpisodes.append(episodeFileFromManual(film.file, record: record))
                    }
                    continue
                case .special:
                    for p in allPaths { seenFilmPaths.insert(p) }
                    guard belongsToThisSeries(record) else { continue }
                    let key = pathKey(for: film.file.url)
                    if seenEpisodePaths.insert(key).inserted {
                        resultEpisodes.append(specialFileFromManual(film.file, record: record, wasAutoSpecial: false))
                    }
                    continue
                case .film:
                    guard belongsToThisSeries(record) else {
                        for p in allPaths { seenFilmPaths.insert(p) }
                        continue
                    }
                    let lockedID = validTMDBID(record.tmdbRef) ?? film.lockedTMDBMovieID
                    let note: TitleDetailPlacementNote? = film.placementNote ?? (record.tmdbRef == nil ? .manual : nil)
                    let updatedFile = film.file.updating(placementNote: .some(note), manualPlacement: .some(record))
                    let updatedFilm = TitleDetailMemberFilm(
                        id: film.id,
                        homeKey: film.homeKey,
                        memberKeys: film.memberKeys,
                        file: updatedFile,
                        files: film.files.map { $0.id == updatedFile.id ? updatedFile : $0 },
                        lockedTMDBMovieID: lockedID,
                        isUserLocked: film.isUserLocked || validTMDBID(record.tmdbRef) != nil,
                        matchedTitle: film.matchedTitle,
                        matchedYear: film.matchedYear,
                        posterFile: film.posterFile,
                        manualPlacement: record,
                        placementNote: note,
                        descriptor: film.descriptor
                    )
                    for p in allPaths { seenFilmPaths.insert(p) }
                    resultFilms.append(updatedFilm)
                }
            } else {
                for p in allPaths { seenFilmPaths.insert(p) }
                resultFilms.append(film)
            }
        }

        // C. Append files manually moved from episode lists to `.film`.
        for film in promotedManualFilms {
            let key = pathKey(for: film.file.url)
            guard seenFilmPaths.insert(key).inserted else { continue }
            resultFilms.append(film)
        }

        // D. Process discovered films-folder files.
        for file in discoveredFilmFiles {
            let key = pathKey(for: file.url)
            guard !seenFilmPaths.contains(key), !seenEpisodePaths.contains(key) else { continue }
            if let record = placement(for: file) {
                switch record.role {
                case .standalone:
                    seenFilmPaths.insert(key)
                    continue
                case .episode:
                    seenFilmPaths.insert(key)
                    guard belongsToThisSeries(record) else { continue }
                    if seenEpisodePaths.insert(key).inserted {
                        resultEpisodes.append(episodeFileFromManual(file, record: record))
                    }
                case .special:
                    seenFilmPaths.insert(key)
                    guard belongsToThisSeries(record) else { continue }
                    if seenEpisodePaths.insert(key).inserted {
                        resultEpisodes.append(specialFileFromManual(file, record: record, wasAutoSpecial: false))
                    }
                case .film:
                    seenFilmPaths.insert(key)
                    guard belongsToThisSeries(record) else { continue }
                    let lockedID = validTMDBID(record.tmdbRef)
                    // File is already inside the series' films folder, so a `匹配…` row (`lockedID != nil`) is not a manual move.
                    let note: TitleDetailPlacementNote? = lockedID == nil ? .manual : nil
                    let updatedFile = file.updating(placementNote: .some(note), manualPlacement: .some(record))
                    resultFilms.append(TitleDetailMemberFilm(
                        id: "film-path:\(key)",
                        file: updatedFile,
                        lockedTMDBMovieID: lockedID,
                        isUserLocked: lockedID != nil,
                        manualPlacement: record,
                        placementNote: note,
                        descriptor: SeriesFilmRules.parseFilmDescriptor(from: file.url, seriesTitles: seriesTitles)
                    ))
                }
            } else {
                seenFilmPaths.insert(key)
                resultFilms.append(TitleDetailMemberFilm(
                    id: "film-path:\(key)",
                    file: file,
                    descriptor: SeriesFilmRules.parseFilmDescriptor(from: file.url, seriesTitles: seriesTitles)
                ))
            }
        }

        return (resultEpisodes, resultFilms)
    }

    private static func isAllowedWebVideoURL(_ url: URL) -> Bool {
        guard !url.isFileURL, !LibraryItem(url: url).isAudio else { return false }
        switch LinkClassifier.classify(url) {
        case .liveRoom, .shortLink:
            return false
        case .videoPage:
            return true
        case .directMedia, .webPage:
            return LiveSiteRegistry.standard.detect(url) == nil
        }
    }

    private func accepts(_ url: URL, allowingNetworkURLs: Set<URL> = []) -> Bool {
        if url.isFileURL { return !LibraryItem(url: url).isAudio && fileExists(url) }
        if acceptsRemote(url) { return true }
        return allowingNetworkURLs.contains(url) && Self.isAllowedWebVideoURL(url)
    }

    /// Reads library technical facts and artwork match metadata for each Home member film folded into a series or film collection.
    private func readMemberFilms(
        _ memberFilms: [HomeMemberFilm],
        filmPosterFiles: [String: URL],
        placementsByPath: [String: MediaPlacementRecord],
        seriesTitles: [String],
        isCollection: Bool = false
    ) -> [TitleDetailMemberFilm] {
        guard !memberFilms.isEmpty else { return [] }
        let mediaIDs = Array(Set(memberFilms.flatMap { $0.title.mediaIDs })).sorted()
        let artworkKeys = Array(Set(memberFilms.flatMap { [$0.title.key] + $0.title.memberKeys })).sorted()

        var mediaByID: [Int64: TitleDetailFile] = [:]
        var artworkByKey: [String: MemberFilmArtwork] = [:]

        if let database = try? SQLiteDatabase(path: databaseURL.path, readOnly: true) {
            if !mediaIDs.isEmpty {
                let idParams = mediaIDs.map { _ in "?" }.joined(separator: ", ")
                let (countsFields, countsJoin) = MediaLibrary.technicalProjection(database)
                if let rows = try? database.query("""
                    SELECT m.*\(countsFields)
                    FROM media m
                    \(countsJoin)
                    WHERE m.id IN (\(idParams))
                    """, mediaIDs.map(SQLiteValue.integer)) {
                    for row in rows {
                        if let file = Self.plainFile(from: row, fileExists: fileExists) {
                            mediaByID[file.id] = file
                        }
                    }
                }
            }
            if !artworkKeys.isEmpty, database.tableExists("artwork") {
                let keyParams = artworkKeys.map { _ in "?" }.joined(separator: ", ")
                let hasMatchedTitle = database.columnExists("matched_title", in: "artwork") && database.columnExists("matched_year", in: "artwork")
                let hasContentMedia = database.columnExists("content_media", in: "artwork")
                let hasRescopedTo = database.columnExists("rescoped_to", in: "artwork")
                    && database.columnExists("source_stamp", in: "artwork")
                var extra = ""
                if hasMatchedTitle { extra += ", matched_title, matched_year" }
                if hasContentMedia { extra += ", content_media" }
                let rescopeClause = Self.activeArtworkClause(alias: "artwork", hasRescopedTo: hasRescopedTo)
                if let rows = try? database.query("""
                    SELECT title_key, source, provider, provider_id, user_locked\(extra)
                    FROM artwork
                    WHERE title_key IN (\(keyParams))\(rescopeClause)
                    """, artworkKeys.map(SQLiteValue.text)) {
                    for row in rows {
                        guard let key = row["title_key"]?.stringValue else { continue }
                        let source = row["source"]?.stringValue ?? ""
                        let provider = Self.text(row["provider"]?.stringValue)
                        let providerID = Self.text(row["provider_id"]?.stringValue)
                        let userLocked = (row["user_locked"]?.intValue ?? 0) != 0
                        let matchedTitle = Self.text(row["matched_title"]?.stringValue)
                        let matchedYear = row["matched_year"].flatMap { value -> Int? in
                            if case .null = value { return nil }
                            return value.intValue.map(Int.init)
                        }
                        let contentMedia = Self.text(row["content_media"]?.stringValue)
                        artworkByKey[key] = MemberFilmArtwork(
                            source: source,
                            provider: provider,
                            providerID: providerID,
                            userLocked: userLocked,
                            matchedTitle: matchedTitle,
                            matchedYear: matchedYear,
                            contentMedia: contentMedia
                        )
                    }
                }
            }
        }

        var result: [TitleDetailMemberFilm] = []
        for member in memberFilms {
            let filmTitle = member.title
            let filmFiles: [TitleDetailFile] = filmTitle.items.compactMap { item in
                guard accepts(item.url) else { return nil }
                if let dbFile = mediaByID[item.id] { return dbFile }
                return TitleDetailFile(
                    id: item.id,
                    url: item.url,
                    title: item.title,
                    duration: item.duration,
                    resumePosition: item.resumePosition,
                    watched: item.watched,
                    lastPlayed: item.lastPlayed,
                    technical: .init(container: Self.text(item.url.pathExtension.lowercased()))
                )
            }
            guard let primary = filmFiles.first(where: { $0.id == filmTitle.resumeItem.id }) ?? filmFiles.first else { continue }
            let art = ([filmTitle.key] + filmTitle.memberKeys).lazy.compactMap { artworkByKey[$0] }.first
            let placement = MediaLibrary.placementPath(for: primary.url, drives: drives).flatMap { placementsByPath[$0] }
            let placementTMDB = placement?.tmdbRef.flatMap { TMDBClient.validDetailProviderID($0) ? $0 : nil }
            let artworkTMDBMovie: String? = {
                guard let art, art.source == ArtworkSource.online.rawValue,
                      art.provider == ArtworkService.tmdb.rawValue,
                      let pid = art.providerID, TMDBClient.validDetailProviderID(pid),
                      art.contentMedia != "tv" else { return nil }
                return pid
            }()
            // D3.3: never strip a user-locked (or stored) TV match into unmatched movie guessing.
            let artworkTMDBTV: String? = {
                guard let art, art.source == ArtworkSource.online.rawValue,
                      art.provider == ArtworkService.tmdb.rawValue,
                      let pid = art.providerID, TMDBClient.validDetailProviderID(pid),
                      art.contentMedia == "tv" else { return nil }
                return pid
            }()
            let lockedID = placementTMDB ?? artworkTMDBMovie ?? (isCollection ? member.tmdbMovieID : nil)
            let lockedTVID = placementTMDB == nil ? artworkTMDBTV : nil
            let isUserLocked = placementTMDB != nil
                || (art?.userLocked == true && (isCollection || artworkTMDBMovie != nil || artworkTMDBTV != nil || art?.source == ArtworkSource.user.rawValue))
            let matchedTitle: String? = {
                if let explicit = art?.matchedTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
                    return explicit
                }
                if isCollection, let memberTitle = member.matchedTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !memberTitle.isEmpty {
                    return memberTitle
                }
                return nil
            }()
            // Only carry a year that comes from a stored online artwork match or collection release date — never a year parsed from a filename.
            let matchedYear: Int? = (art?.source == ArtworkSource.online.rawValue ? art?.matchedYear : nil)
                ?? (isCollection ? (member.matchedYear ?? TitleDetailFormat.year(of: member.releaseDate)) : nil)
            let note: TitleDetailPlacementNote? = member.isManual ? .manual : nil
            let posterFile = filmPosterFiles[filmTitle.key]
            let descriptor = isCollection
                ? SeriesFilmRules.ParsedFilmDescriptor(partNumber: nil, subtitle: nil)
                : SeriesFilmRules.parseFilmDescriptor(from: primary.url, seriesTitles: seriesTitles)
            let primaryParsed = Self.parse(primary.url)
            let unitFolderName = isCollection ? nil : primaryParsed.subfolderTitle.flatMap { MediaTitleParser.weakUnitFolderLabel($0) == nil ? $0 : nil }
            let unitCompositeKey = unitFolderName != nil ? primaryParsed.titleKey : nil
            let fallbackMatchedTitle = matchedTitle ?? (descriptor.isEmpty ? (unitFolderName ?? filmTitle.displayTitle) : nil)
            let updatedPrimary = primary.updating(placementNote: .some(note), manualPlacement: .some(placement))
            let updatedFiles = filmFiles.map { $0.id == updatedPrimary.id ? updatedPrimary : $0 }
            result.append(TitleDetailMemberFilm(
                id: filmTitle.key,
                homeKey: filmTitle.key,
                memberKeys: filmTitle.memberKeys,
                file: updatedPrimary,
                files: updatedFiles,
                lockedTMDBMovieID: lockedID,
                lockedTMDBTVSeriesID: lockedTVID,
                isUserLocked: isUserLocked,
                matchedTitle: fallbackMatchedTitle,
                matchedYear: matchedYear,
                posterFile: posterFile,
                manualPlacement: placement,
                placementNote: note,
                descriptor: descriptor,
                unitFolderName: unitFolderName,
                unitCompositeKey: unitCompositeKey,
                releaseDate: member.releaseDate
            ))
        }
        return result
    }

    private struct MemberFilmArtwork {
        let source: String
        let provider: String?
        let providerID: String?
        let userLocked: Bool
        let matchedTitle: String?
        let matchedYear: Int?
        let contentMedia: String?
    }

    private static func plainFile(from row: [String: SQLiteValue], fileExists: (URL) -> Bool) -> TitleDetailFile? {
        guard let id = row["id"]?.intValue, let path = row["path"]?.stringValue else { return nil }
        let url = MediaLibrary.url(fromStored: path)
        let width = row["width"]?.intValue ?? 0
        let height = row["height"]?.intValue ?? 0
        let resolution = width > 0 && height > 0
            ? TitleDetailTechnicalFacts.Resolution(width: Int(width), height: Int(height))
            : nil
        let technical = TitleDetailTechnicalFacts(
            container: Self.text(row["container"]?.stringValue) ?? Self.text(url.pathExtension.lowercased()),
            videoCodec: Self.text(row["video_codec"]?.stringValue),
            audioCodec: Self.text(row["audio_codec"]?.stringValue),
            resolution: resolution,
            audioTrackCount: row["audio_count"]?.intValue.flatMap { $0 >= 0 ? Int($0) : nil },
            subtitleTrackCount: row["subtitle_count"]?.intValue.flatMap { $0 >= 0 ? Int($0) : nil },
            chapterCount: MediaLibrary.storedChapterCount(in: row)
        )
        let frame = row["thumbnail_path"]?.stringValue.flatMap { path -> URL? in
            guard path.hasPrefix("/") else { return nil }
            let file = URL(fileURLWithPath: path)
            return fileExists(file) ? file : nil
        }
        let lastPlayed = row["last_played"]?.doubleValue.flatMap { seconds -> Date? in
            seconds.isFinite && seconds > 0 ? Date(timeIntervalSince1970: seconds) : nil
        }
        return TitleDetailFile(
            id: id,
            url: url,
            title: Self.text(row["title"]?.stringValue) ?? url.deletingPathExtension().lastPathComponent,
            duration: row["duration"]?.doubleValue ?? 0,
            resumePosition: row["resume_position"]?.doubleValue ?? 0,
            watched: row["watched"]?.boolValue ?? false,
            lastPlayed: lastPlayed,
            technical: technical,
            frameThumbnailFile: frame
        )
    }

    /// SQL filter delegating to `ArtworkStore.activeArtworkSQLClause` so pending-rescope rows and cleared-rescope
    /// stubs are excluded while preserving 0.6.2 compatibility (including locks re-written on 0.6.2).
    private static func activeArtworkClause(alias: String, hasRescopedTo: Bool) -> String {
        ArtworkStore.activeArtworkSQLClause(alias: alias, hasRescopedTo: hasRescopedTo)
    }

    private static func folderSeason(of url: URL) -> Int? {
        let parent = url.deletingLastPathComponent().lastPathComponent
        guard !parent.isEmpty, parent != "/",
              let season = MediaTitleParser.seasonNumber(ofFolderName: parent), season > 0 else { return nil }
        return season
    }

    func readUnitDecisions(anchorKeys: [String]) -> [Int: SeriesUnitDecision] {
        let uniqueKeys = Array(Set(anchorKeys.filter { !$0.isEmpty })).sorted()
        guard !uniqueKeys.isEmpty,
              let database = try? SQLiteDatabase(path: databaseURL.path, readOnly: true),
              database.tableExists("series_unit_decision") else { return [:] }
        let placeholders = uniqueKeys.map { _ in "?" }.joined(separator: ", ")
        guard let rows = try? database.query("""
            SELECT anchor_key, season, decision, provider, provider_id, media, matched_title, matched_year, user_locked, decided_at
            FROM series_unit_decision
            WHERE anchor_key IN (\(placeholders))
            """, uniqueKeys.map(SQLiteValue.text)) else { return [:] }
        var result: [Int: SeriesUnitDecision] = [:]
        for row in rows {
            guard let anchorKey = Self.text(row["anchor_key"]?.stringValue),
                  let seasonRaw = row["season"]?.intValue, seasonRaw >= 1,
                  let kindRaw = row["decision"]?.stringValue,
                  let kind = SeriesUnitDecisionKind(rawValue: kindRaw) else { continue }
            let season = Int(seasonRaw)
            let media = Self.text(row["media"]?.stringValue).flatMap(TMDBMediaType.init(rawValue:))
            let matchedYear = row["matched_year"].flatMap { value -> Int? in
                if case .null = value { return nil }
                return value.intValue.map(Int.init)
            }
            let decision = SeriesUnitDecision(
                anchorKey: anchorKey,
                season: season,
                decision: kind,
                provider: Self.text(row["provider"]?.stringValue),
                providerID: Self.text(row["provider_id"]?.stringValue),
                media: media,
                matchedTitle: Self.text(row["matched_title"]?.stringValue),
                matchedYear: matchedYear,
                userLocked: (row["user_locked"]?.intValue ?? 0) != 0,
                decidedAt: Date(timeIntervalSince1970: row["decided_at"]?.doubleValue ?? 0)
            )
            if let existing = result[season] {
                if decision.userLocked && !existing.userLocked {
                    result[season] = decision
                } else if decision.userLocked == existing.userLocked, decision.decidedAt > existing.decidedAt {
                    result[season] = decision
                }
            } else {
                result[season] = decision
            }
        }
        return result
    }

    func readArtworkByKeys(_ keys: [String]) -> [String: SplitUnitArtwork] {
        let uniqueKeys = Array(Set(keys.filter { !$0.isEmpty })).sorted()
        guard !uniqueKeys.isEmpty,
              let database = try? SQLiteDatabase(path: databaseURL.path, readOnly: true),
              database.tableExists("artwork") else { return [:] }
        let placeholders = uniqueKeys.map { _ in "?" }.joined(separator: ", ")
        let hasMatchedTitle = database.columnExists("matched_title", in: "artwork") && database.columnExists("matched_year", in: "artwork")
        let hasContentMedia = database.columnExists("content_media", in: "artwork")
        let hasRescopedTo = database.columnExists("rescoped_to", in: "artwork")
            && database.columnExists("source_stamp", in: "artwork")
        var extra = ""
        if hasMatchedTitle { extra += ", matched_title, matched_year" }
        if hasContentMedia { extra += ", content_media" }
        let rescopeClause = Self.activeArtworkClause(alias: "artwork", hasRescopedTo: hasRescopedTo)
        guard let rows = try? database.query("""
            SELECT title_key, source, provider, provider_id, user_locked\(extra)
            FROM artwork
            WHERE title_key IN (\(placeholders))\(rescopeClause)
            """, uniqueKeys.map(SQLiteValue.text)) else { return [:] }
        var result: [String: SplitUnitArtwork] = [:]
        for row in rows {
            guard let key = row["title_key"]?.stringValue else { continue }
            let matchedYear = row["matched_year"].flatMap { value -> Int? in
                if case .null = value { return nil }
                return value.intValue.map(Int.init)
            }
            result[key] = SplitUnitArtwork(
                source: row["source"]?.stringValue ?? "",
                provider: Self.text(row["provider"]?.stringValue),
                providerID: Self.text(row["provider_id"]?.stringValue),
                userLocked: (row["user_locked"]?.intValue ?? 0) != 0,
                matchedTitle: Self.text(row["matched_title"]?.stringValue),
                matchedYear: matchedYear,
                contentMedia: Self.text(row["content_media"]?.stringValue)
            )
        }
        return result
    }

    /// The wall's members, any other locally identified rows with those series keys, and unidentified files
    /// from the same indexed library folders. Folder candidates must still match the parser's local title key.
    private func rows(ids: [Int64], keys: [String], splitUnitSeason: Int? = nil) -> [[String: SQLiteValue]]? {
        guard (!ids.isEmpty || !keys.isEmpty), !keys.isEmpty,
              let database = try? SQLiteDatabase(path: databaseURL.path, readOnly: true) else { return nil }
        let keyParameters = keys.map { _ in "?" }.joined(separator: ", ")
        let (countsFields, countsJoin) = MediaLibrary.technicalProjection(database)
        let includesArtwork = database.tableExists("artwork")
        let hasMatchedTitle = includesArtwork && database.columnExists("matched_title", in: "artwork") && database.columnExists("matched_year", in: "artwork")
        let hasContentMedia = includesArtwork && database.columnExists("content_media", in: "artwork")
        let hasRescopedTo = includesArtwork
            && database.columnExists("rescoped_to", in: "artwork")
            && database.columnExists("source_stamp", in: "artwork")
        var artworkFields = includesArtwork ? ", a.user_locked AS artwork_user_locked" : ""
        if hasMatchedTitle { artworkFields += ", a.matched_title AS artwork_matched_title, a.matched_year AS artwork_matched_year" }
        if hasContentMedia { artworkFields += ", a.content_media AS artwork_content_media" }
        let rescopeClause = Self.activeArtworkClause(alias: "a", hasRescopedTo: hasRescopedTo)
        let artworkJoin = includesArtwork ? "LEFT JOIN artwork a ON a.title_key = i.series_key AND i.series_key != ''\(rescopeClause)" : ""

        let homeFilesSQL: String
        var arguments: [SQLiteValue] = []
        if ids.isEmpty {
            homeFilesSQL = "SELECT id, folder_id FROM media WHERE 0"
        } else {
            let idParameters = ids.map { _ in "?" }.joined(separator: ", ")
            homeFilesSQL = "SELECT id, folder_id FROM media WHERE id IN (\(idParameters))"
            arguments.append(contentsOf: ids.map(SQLiteValue.integer))
        }
        let seedFoldersSQL: String
        if let splitUnitSeason {
            seedFoldersSQL = """
                SELECT folder_id FROM home_files
                UNION SELECT m2.folder_id FROM media_identity mi
                    JOIN media m2 ON m2.id = mi.media_id
                    WHERE mi.series_key IN (\(keyParameters)) AND mi.season = ?
                """
            arguments.append(contentsOf: keys.map(SQLiteValue.text))
            arguments.append(.integer(Int64(splitUnitSeason)))
        } else {
            seedFoldersSQL = "SELECT folder_id FROM home_files"
        }
        arguments.append(contentsOf: keys.map(SQLiteValue.text))
        return try? database.query("""
            WITH home_files AS (\(homeFilesSQL)),
                 seed_folders AS (\(seedFoldersSQL)),
                 title_files AS (
                    SELECT id FROM home_files
                    UNION SELECT media_id FROM media_identity WHERE series_key IN (\(keyParameters))
                    UNION SELECT candidate.id FROM media candidate
                        WHERE candidate.folder_id IN (SELECT folder_id FROM seed_folders)
                        AND NOT EXISTS (SELECT 1 FROM media_identity WHERE media_id = candidate.id)
                 )
            SELECT m.*, i.media_id AS identity_id, i.kind AS identity_kind, i.series_key, i.source AS identity_source,
                   i.season, i.season_end, i.episode, i.episode_end\(artworkFields)\(countsFields)
            FROM title_files f JOIN media m ON m.id = f.id
            LEFT JOIN media_identity i ON i.media_id = m.id
            \(artworkJoin)
            \(countsJoin)
            ORDER BY m.last_played DESC, m.id DESC
            """, arguments)
    }

    private static func parse(_ url: URL) -> ParsedMediaTitle {
        MediaTitleParser.parse(url: url)
    }

    private static func text(_ value: String?) -> String? {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return value
    }

    private struct Entry {
        let file: TitleDetailFile
        let kind: MediaTitleKind
        let key: String
        let userLocked: Bool
        let matchedTitle: String?
        let matchedYear: Int?
        let contentMedia: String?
        let parsed: ParsedMediaTitle

        /// The season number (> 0) a file counts under for unit-scope matching; nil for specials or season-less files.
        /// The file's own parse comes first, then its folder's label; the stored season is only the last resort, because a
        /// file that was placed elsewhere (or healed) may carry a season that no longer says which folder it sits in.
        var effectiveUnitSeason: Int? {
            guard !file.isSpecialGroupMember else { return nil }
            if let s = parsed.season, s > 0 { return s }
            if let s = TitleDetailLocalReader.folderSeason(of: file.url) { return s }
            if let s = file.season, s > 0 { return s }
            return nil
        }

        func belongsTo(isSeries: Bool) -> Bool {
            if contentMedia == "tv" { return isSeries }
            switch kind {
            case .episode, .special, .seriesFolder: return isSeries
            case .movie, .homeVideo, .recording: return !isSeries
            case .unknown, .extra: return true
            }
        }

        init?(row: [String: SQLiteValue], fileExists: (URL) -> Bool) {
            guard let id = row["id"]?.intValue, let path = row["path"]?.stringValue else { return nil }
            let url = MediaLibrary.url(fromStored: path)
            let hasIdentity = row["identity_id"]?.intValue != nil
            let parsed = TitleDetailLocalReader.parse(url)
            self.parsed = parsed
            let storedKey = TitleDetailLocalReader.text(row["series_key"]?.stringValue) ?? ""
            let identitySource = row["identity_source"]?.stringValue ?? IdentitySource.name.rawValue
            let userLocked = (row["artwork_user_locked"]?.intValue ?? 0) != 0
            self.userLocked = userLocked
            self.matchedTitle = TitleDetailLocalReader.text(row["artwork_matched_title"]?.stringValue)
            self.matchedYear = row["artwork_matched_year"].flatMap { value in
                if case .null = value { return nil }
                return value.intValue.map(Int.init)
            }
            self.contentMedia = TitleDetailLocalReader.text(row["artwork_content_media"]?.stringValue)
            let useStoredIdentity = hasIdentity && !HomeModelBuilder.shouldHealStoredIdentity(
                storedKey: storedKey, sourceRaw: identitySource, userLocked: userLocked, parsed: parsed)
            let storedKind = row["identity_kind"]?.stringValue.flatMap(MediaTitleKind.init(rawValue:)) ?? parsed.kind
            let storedSeason = row["season"]?.intValue.map(Int.init)
            let storedEpisode = row["episode"]?.intValue.map(Int.init)
            let healSpecial = useStoredIdentity && HomeModelBuilder.shouldHealStoredSpecialClassification(
                sourceRaw: identitySource, storedEpisode: storedEpisode,
                storedKind: storedKind, storedSeason: storedSeason, parsed: parsed)
            let healEpisode = useStoredIdentity && !healSpecial && HomeModelBuilder.shouldHealStoredEpisodeNumber(
                sourceRaw: identitySource, storedEpisode: storedEpisode, parsed: parsed)
            let keepStored = useStoredIdentity && !healSpecial
            kind = keepStored ? (healEpisode && storedKind == .unknown ? parsed.kind : storedKind) : parsed.kind
            key = useStoredIdentity ? (storedKey.isEmpty ? parsed.titleKey : storedKey) : parsed.titleKey
            let width = row["width"]?.intValue ?? 0
            let height = row["height"]?.intValue ?? 0
            let resolution = width > 0 && height > 0
                ? TitleDetailTechnicalFacts.Resolution(width: Int(width), height: Int(height))
                : nil
            let technical = TitleDetailTechnicalFacts(
                container: TitleDetailLocalReader.text(row["container"]?.stringValue) ?? TitleDetailLocalReader.text(url.pathExtension.lowercased()),
                videoCodec: TitleDetailLocalReader.text(row["video_codec"]?.stringValue),
                audioCodec: TitleDetailLocalReader.text(row["audio_codec"]?.stringValue),
                resolution: resolution,
                audioTrackCount: row["audio_count"]?.intValue.flatMap { $0 >= 0 ? Int($0) : nil },
                subtitleTrackCount: row["subtitle_count"]?.intValue.flatMap { $0 >= 0 ? Int($0) : nil },
                chapterCount: MediaLibrary.storedChapterCount(in: row))
            let frame = row["thumbnail_path"]?.stringValue.flatMap { path -> URL? in
                guard path.hasPrefix("/") else { return nil }
                let file = URL(fileURLWithPath: path)
                return fileExists(file) ? file : nil
            }
            let lastPlayed = row["last_played"]?.doubleValue.flatMap { seconds -> Date? in
                seconds.isFinite && seconds > 0 ? Date(timeIntervalSince1970: seconds) : nil
            }
            let season = keepStored ? (healEpisode ? (parsed.season ?? storedSeason) : storedSeason) : parsed.season
            let seasonEnd = keepStored ? (healEpisode ? (parsed.seasonEnd ?? row["season_end"]?.intValue.map(Int.init)) : row["season_end"]?.intValue.map(Int.init)) : parsed.seasonEnd
            let episode = keepStored ? (healEpisode ? parsed.episode : storedEpisode) : parsed.episode
            let episodeEnd = keepStored ? (healEpisode ? parsed.episodeEnd : row["episode_end"]?.intValue.map(Int.init)) : parsed.episodeEnd
            let useParsedSpecialFields = !keepStored || kind == .special || season == 0
            file = TitleDetailFile(id: id, url: url,
                                   title: TitleDetailLocalReader.text(row["title"]?.stringValue) ?? url.deletingPathExtension().lastPathComponent,
                                   season: season,
                                   seasonEnd: seasonEnd,
                                   episode: episode,
                                   episodeEnd: episodeEnd,
                                   episodeTitle: parsed.episodeTitle,
                                   isSpecial: kind == .special,
                                   fractionalEpisode: useParsedSpecialFields && episode == nil ? parsed.fractionalEpisode : nil,
                                   specialTag: useParsedSpecialFields ? parsed.specialTag : nil,
                                   duration: row["duration"]?.doubleValue ?? 0,
                                   resumePosition: row["resume_position"]?.doubleValue ?? 0, watched: row["watched"]?.boolValue ?? false,
                                   lastPlayed: lastPlayed, technical: technical, frameThumbnailFile: frame)
        }
    }
}
