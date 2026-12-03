import Foundation

/// Reads just one title and its identified files over a separate library connection so page assembly can run off the main actor.
public struct TitleDetailLocalReader: Sendable {
    private let databaseURL: URL
    let fileExists: @Sendable (URL) -> Bool
    private let acceptsRemote: @Sendable (URL) -> Bool
    private let drives: any RemoteDriveResolving

    struct RawRead: Sendable {
        let local: TitleDetailLocal
        let rawFiles: [TitleDetailFile]
        let rawFilms: [TitleDetailMemberFilm]
        let placementsByPath: [String: MediaPlacementRecord]
        let preferredFileID: Int64?
        let seriesKeys: Set<String>
        let seriesTitles: [String]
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

    func readWithRawFiles(
        title: HomeTitle,
        posterFile: URL?,
        filmPosterFiles: [String: URL] = [:]
    ) -> RawRead {
        let keys = Set(title.memberKeys + [title.key])
        let suffix = HomeModelBuilder.filmKeySuffix
        // A film can acquire the wall's collision suffix after it has already been identified.
        let searchKeys = keys.union(keys.filter { $0.hasSuffix(suffix) }.map { String($0.dropLast(suffix.count)) })
        let homeIDs = Set(title.mediaIDs)
        let isSeries = title.kind == .series
        let entries = rows(ids: homeIDs.sorted(), keys: searchKeys.sorted())?.compactMap { row -> Entry? in
            guard let entry = Entry(row: row, fileExists: fileExists) else { return nil }
            guard homeIDs.contains(entry.file.id) || (searchKeys.contains(entry.key) && entry.belongsTo(isSeries: isSeries)) else { return nil }
            return accepts(entry.file.url) ? entry : nil
        }
        let rawEpisodeFiles = entries?.map(\.file) ?? title.items.filter { accepts($0.url) }.map { item in
            let parsed = Self.parse(item.url)
            let isSpecial = item.season == 0 || (item.season == nil && parsed.kind == .special)
            return TitleDetailFile(id: item.id, url: item.url, title: item.title, season: item.season, seasonEnd: parsed.seasonEnd,
                                   episode: item.episode, episodeEnd: parsed.episodeEnd, episodeTitle: parsed.episodeTitle,
                                   isSpecial: isSpecial,
                                   fractionalEpisode: isSpecial && item.episode == nil ? parsed.fractionalEpisode : nil,
                                   specialTag: isSpecial ? parsed.specialTag : nil,
                                   duration: item.duration, resumePosition: item.resumePosition, watched: item.watched,
                                   lastPlayed: item.lastPlayed, technical: .init(container: Self.text(item.url.pathExtension.lowercased())))
        }
        let kind: TitleDetailKind
        if isSeries {
            kind = .series
        } else {
            let lockedMovie = entries?.contains { $0.userLocked && $0.contentMedia == "movie" } == true
            let isFilm = lockedMovie || (entries?.contains { $0.kind == .movie } ?? (title.guess == .film || title.guess == .anime))
            kind = isFilm ? .film : .other
        }
        let lockedMatchedTitle = entries?.first(where: { $0.userLocked && $0.matchedTitle != nil })?.matchedTitle
        let resolvedDisplayTitle = lockedMatchedTitle ?? title.displayTitle
        let resolvedYear = entries?.first(where: { $0.userLocked && $0.matchedYear != nil })?.matchedYear ?? title.year
        let seriesTitles = [resolvedDisplayTitle, title.displayTitle].filter { !$0.isEmpty }

        var placementsByPath: [String: MediaPlacementRecord] = [:]
        var rawFilms: [TitleDetailMemberFilm] = []
        if isSeries {
            var pathsToQuery = Set<String>()
            for file in rawEpisodeFiles {
                for url in file.allURLs {
                    if let p = MediaLibrary.placementPath(for: url, drives: drives) { pathsToQuery.insert(p) }
                }
            }
            for member in title.memberFilms {
                for item in member.title.items {
                    if let p = MediaLibrary.placementPath(for: item.url, drives: drives) { pathsToQuery.insert(p) }
                }
            }
            placementsByPath = readPlacements(paths: Array(pathsToQuery), seriesKeys: Array(searchKeys))
            rawFilms = readMemberFilms(
                title.memberFilms,
                filmPosterFiles: filmPosterFiles,
                placementsByPath: placementsByPath,
                seriesTitles: seriesTitles
            )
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
        } else {
            applied = (rawEpisodeFiles, [])
        }

        // The wall tile plays its resume item; the page's Continue follows it when that file is still listed.
        let preferredFileID = applied.episodes.contains { $0.id == title.resumeItem.id }
            ? title.resumeItem.id
            : (applied.episodes.first(where: \.isResumable)?.id ?? applied.episodes.first?.id)
        let local = TitleDetailLocal(
            titleKey: title.key,
            displayTitle: resolvedDisplayTitle,
            year: resolvedYear,
            kind: kind,
            posterFile: posterFile,
            files: applied.episodes,
            preferredFileID: preferredFileID,
            matchedTitle: lockedMatchedTitle,
            films: applied.films,
            initialFilmKey: title.resumesMemberFilmKey,
            fileExists: fileExists
        )
        return RawRead(
            local: local,
            rawFiles: rawEpisodeFiles,
            rawFilms: rawFilms,
            placementsByPath: placementsByPath,
            preferredFileID: preferredFileID,
            seriesKeys: searchKeys,
            seriesTitles: seriesTitles
        )
    }

    /// Reads `media_placement` rows for additional discovered paths (catches `.standalone` / `.episode` / `.special` /
    /// `.film` overrides on unplayed files discovered from folders).
    func readPlacements(paths: [String], seriesKeys: [String] = []) -> [String: MediaPlacementRecord] {
        guard !paths.isEmpty || !seriesKeys.isEmpty,
              let database = try? SQLiteDatabase(path: databaseURL.path, readOnly: true),
              database.tableExists("media_placement") else { return [:] }
        var clauses: [String] = []
        var arguments: [SQLiteValue] = []
        if !paths.isEmpty {
            let uniquePaths = Array(Set(paths)).sorted()
            let placeholders = uniquePaths.map { _ in "?" }.joined(separator: ", ")
            clauses.append("path IN (\(placeholders))")
            arguments.append(contentsOf: uniquePaths.map(SQLiteValue.text))
        }
        if !seriesKeys.isEmpty {
            let uniqueKeys = Array(Set(seriesKeys)).sorted()
            let placeholders = uniqueKeys.map { _ in "?" }.joined(separator: ", ")
            clauses.append("series_key IN (\(placeholders))")
            arguments.append(contentsOf: uniqueKeys.map(SQLiteValue.text))
        }
        guard !clauses.isEmpty else { return [:] }
        let sql = "SELECT path, role, series_key, tmdb_ref, updated_at FROM media_placement WHERE " + clauses.joined(separator: " OR ")
        guard let rows = try? database.query(sql, arguments) else { return [:] }
        var result: [String: MediaPlacementRecord] = [:]
        for row in rows {
            guard let path = row["path"]?.stringValue,
                  let roleRaw = row["role"]?.stringValue,
                  let role = MediaPlacementRole(rawValue: roleRaw) else { continue }
            let seriesKey = Self.text(row["series_key"]?.stringValue)
            let tmdbRef = Self.text(row["tmdb_ref"]?.stringValue)
            let updatedAt = row["updated_at"]?.doubleValue ?? 0
            result[path] = MediaPlacementRecord(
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

    private func accepts(_ url: URL) -> Bool {
        if url.isFileURL { return !LibraryItem(url: url).isAudio && fileExists(url) }
        return acceptsRemote(url)
    }

    /// Reads library technical facts and artwork match metadata for each Home member film folded into the series.
    private func readMemberFilms(
        _ memberFilms: [HomeMemberFilm],
        filmPosterFiles: [String: URL],
        placementsByPath: [String: MediaPlacementRecord],
        seriesTitles: [String]
    ) -> [TitleDetailMemberFilm] {
        guard !memberFilms.isEmpty else { return [] }
        let mediaIDs = Array(Set(memberFilms.flatMap { $0.title.mediaIDs })).sorted()
        let artworkKeys = Array(Set(memberFilms.flatMap { [$0.title.key] + $0.title.memberKeys })).sorted()

        var mediaByID: [Int64: TitleDetailFile] = [:]
        var artworkByKey: [String: MemberFilmArtwork] = [:]

        if let database = try? SQLiteDatabase(path: databaseURL.path, readOnly: true) {
            if !mediaIDs.isEmpty {
                let idParams = mediaIDs.map { _ in "?" }.joined(separator: ", ")
                let includesCounts = database.tableExists("media_track_counts")
                let countsFields = includesCounts ? ", t.audio_count, t.subtitle_count" : ""
                let countsJoin = includesCounts ? "LEFT JOIN media_track_counts t ON t.media_id = m.id" : ""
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
                var extra = ""
                if hasMatchedTitle { extra += ", matched_title, matched_year" }
                if hasContentMedia { extra += ", content_media" }
                if let rows = try? database.query("""
                    SELECT title_key, source, provider, provider_id, user_locked\(extra)
                    FROM artwork
                    WHERE title_key IN (\(keyParams))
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
            let lockedID = placementTMDB ?? artworkTMDBMovie
            let lockedTVID = placementTMDB == nil ? artworkTMDBTV : nil
            let isUserLocked = placementTMDB != nil || (art?.userLocked == true && (artworkTMDBMovie != nil || artworkTMDBTV != nil))
            let matchedTitle: String? = {
                if let explicit = art?.matchedTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
                    return explicit
                }
                return nil
            }()
            // Only carry a year that comes from a stored online artwork match — never a year parsed from a filename.
            let matchedYear: Int? = (art?.source == ArtworkSource.online.rawValue) ? art?.matchedYear : nil
            let note: TitleDetailPlacementNote? = member.isManual ? .manual : nil
            let posterFile = filmPosterFiles[filmTitle.key]
            let descriptor = SeriesFilmRules.parseFilmDescriptor(from: primary.url, seriesTitles: seriesTitles)
            let primaryParsed = Self.parse(primary.url)
            let unitFolderName = primaryParsed.subfolderTitle.flatMap { MediaTitleParser.weakUnitFolderLabel($0) == nil ? $0 : nil }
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
                unitCompositeKey: unitCompositeKey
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
            subtitleTrackCount: row["subtitle_count"]?.intValue.flatMap { $0 >= 0 ? Int($0) : nil }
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

    /// The wall's members, any other locally identified rows with those series keys, and unidentified files
    /// from the same indexed library folders. Folder candidates must still match the parser's local title key.
    private func rows(ids: [Int64], keys: [String]) -> [[String: SQLiteValue]]? {
        guard !ids.isEmpty, !keys.isEmpty,
              let database = try? SQLiteDatabase(path: databaseURL.path, readOnly: true) else { return nil }
        let idParameters = ids.map { _ in "?" }.joined(separator: ", ")
        let keyParameters = keys.map { _ in "?" }.joined(separator: ", ")
        let includesCounts = database.tableExists("media_track_counts")
        let countsFields = includesCounts ? ", t.audio_count, t.subtitle_count" : ""
        let countsJoin = includesCounts ? "LEFT JOIN media_track_counts t ON t.media_id = m.id" : ""
        let includesArtwork = database.tableExists("artwork")
        let hasMatchedTitle = includesArtwork && database.columnExists("matched_title", in: "artwork") && database.columnExists("matched_year", in: "artwork")
        let hasContentMedia = includesArtwork && database.columnExists("content_media", in: "artwork")
        var artworkFields = includesArtwork ? ", a.user_locked AS artwork_user_locked" : ""
        if hasMatchedTitle { artworkFields += ", a.matched_title AS artwork_matched_title, a.matched_year AS artwork_matched_year" }
        if hasContentMedia { artworkFields += ", a.content_media AS artwork_content_media" }
        let artworkJoin = includesArtwork ? "LEFT JOIN artwork a ON a.title_key = i.series_key AND i.series_key != ''" : ""
        return try? database.query("""
            WITH home_files AS (SELECT id, folder_id FROM media WHERE id IN (\(idParameters))),
                 title_files AS (
                    SELECT id FROM home_files
                    UNION SELECT media_id FROM media_identity WHERE series_key IN (\(keyParameters))
                    UNION SELECT candidate.id FROM media candidate
                        WHERE candidate.folder_id IN (SELECT folder_id FROM home_files)
                        AND NOT EXISTS (SELECT 1 FROM media_identity WHERE media_id = candidate.id)
                 )
            SELECT m.*, i.media_id AS identity_id, i.kind AS identity_kind, i.series_key, i.source AS identity_source,
                   i.season, i.season_end, i.episode, i.episode_end\(artworkFields)\(countsFields)
            FROM title_files f JOIN media m ON m.id = f.id
            LEFT JOIN media_identity i ON i.media_id = m.id
            \(artworkJoin)
            \(countsJoin)
            ORDER BY m.last_played DESC, m.id DESC
            """, ids.map(SQLiteValue.integer) + keys.map(SQLiteValue.text))
    }

    private static func parse(_ url: URL) -> ParsedMediaTitle {
        url.isFileURL ? MediaTitleParser.parse(url: url) : MediaTitleParser.parse(path: url.path)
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
                subtitleTrackCount: row["subtitle_count"]?.intValue.flatMap { $0 >= 0 ? Int($0) : nil })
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
