import Foundation

/// Pure, stateless film identification, sorting, and length-fallback classification for Home series pages
/// (Decisions 3, 5, 6, 10). Never touches disk or network.
public enum SeriesFilmMatcher {
    public struct FilmMatchResult: Equatable, Sendable {
        public var tmdbMovieID: String
        public var candidate: TMDBMovieCandidate?
        public var details: TMDBTitleDetails?
        public var matchedByLength: Bool

        public init(
            tmdbMovieID: String,
            candidate: TMDBMovieCandidate? = nil,
            details: TMDBTitleDetails? = nil,
            matchedByLength: Bool = false
        ) {
            self.tmdbMovieID = tmdbMovieID
            self.candidate = candidate
            self.details = details
            self.matchedByLength = matchedByLength
        }
    }

    public struct LengthClassificationResult: Equatable, Sendable {
        public var episodeFiles: [TitleDetailFile]
        public var promotedFilms: [TitleDetailMemberFilm]
        public var promotedFilmMatches: [String: FilmMatchResult]
        public var promotedSpecialMatches: [Int64: TMDBEpisodeDetails]
    }

    /// Minimum duration (seconds) for an episode-folder file to be promoted to a film by length (60 minutes).
    public static let minimumFilmSeconds: Double = 3600
    /// Minimum multiple of the series' median episode length for film length promotion (2.2×).
    public static let filmMedianMultiplier: Double = 2.2
    /// Minimum duration tolerance in seconds (±3 minutes).
    public static let minimumToleranceSeconds: Double = 180
    /// Relative duration tolerance (±3%).
    public static let relativeTolerance: Double = 0.03

    /// Whether `fileSeconds` matches `candidateMinutes` within `max(±3 min, ±3%)` (Decision 3).
    public static func durationsMatch(fileSeconds: Double, candidateMinutes: Int) -> Bool {
        guard fileSeconds.isFinite, fileSeconds > 0, candidateMinutes > 0 else { return false }
        let candidateSeconds = Double(candidateMinutes) * 60.0
        let tolerance = max(minimumToleranceSeconds, relativeTolerance * candidateSeconds)
        return abs(fileSeconds - candidateSeconds) <= tolerance
    }

    /// Median regular-episode duration in seconds, falling back to TMDB's episode runtime when local episodes lack durations.
    public static func medianEpisodeDuration(files: [TitleDetailFile], tmdbRuntimeMinutes: Int?) -> Double? {
        let regularNumbered = files
            .filter { !$0.isSpecialGroupMember && $0.episode != nil && !TitleDetailFormat.isRange($0) && $0.duration > 0 }
            .map(\.duration)
            .sorted()
        let pool: [Double]
        if regularNumbered.count >= 2 {
            pool = regularNumbered
        } else {
            let anyRegular = files
                .filter { !$0.isSpecialGroupMember && !TitleDetailFormat.isRange($0) && $0.duration > 0 }
                .map(\.duration)
                .sorted()
            if anyRegular.count >= 2 {
                pool = anyRegular
            } else if let tmdbRuntimeMinutes, tmdbRuntimeMinutes > 0 {
                return Double(tmdbRuntimeMinutes) * 60.0
            } else {
                pool = anyRegular
            }
        }
        guard !pool.isEmpty else {
            if let tmdbRuntimeMinutes, tmdbRuntimeMinutes > 0 {
                return Double(tmdbRuntimeMinutes) * 60.0
            }
            return nil
        }
        let mid = pool.count / 2
        if pool.count % 2 == 1 {
            return pool[mid]
        }
        return (pool[mid - 1] + pool[mid]) / 2.0
    }

    /// Threshold (seconds) above which a regular-folder file's length clearly contradicts a regular episode.
    public static func filmLengthThreshold(medianEpisodeSeconds: Double) -> Double {
        max(minimumFilmSeconds, filmMedianMultiplier * medianEpisodeSeconds)
    }

    /// Filters TMDB movie search candidates using Rule B's full series-title matching guards
    /// (minimum series title length, prefix + title boundary, year plausibility, and animation/live-action consistency).
    public static func filterCandidates(
        _ candidates: [TMDBMovieCandidate],
        seriesTitles: [String],
        seriesYear: Int? = nil,
        seriesFacts: PosterContentFacts? = nil
    ) -> [TMDBMovieCandidate] {
        let nonEmptyTitles = seriesTitles.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !nonEmptyTitles.isEmpty else { return candidates }
        return candidates.filter { candidate in
            let filmYear = TitleDetailFormat.year(of: candidate.releaseDate)
            let filmFacts: PosterContentFacts? = candidate.genreIDs.isEmpty
                ? nil
                : PosterContentFacts(media: .movie, genreIDs: candidate.genreIDs)
            if SeriesFilmRules.matchesSeriesByTitle(
                filmTitle: candidate.title,
                filmYear: filmYear,
                filmFacts: filmFacts,
                seriesTitles: nonEmptyTitles,
                seriesYear: seriesYear,
                seriesFacts: seriesFacts
            ) {
                return true
            }
            if let original = candidate.originalTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
               !original.isEmpty, original != candidate.title {
                return SeriesFilmRules.matchesSeriesByTitle(
                    filmTitle: original,
                    filmYear: filmYear,
                    filmFacts: filmFacts,
                    seriesTitles: nonEmptyTitles,
                    seriesYear: seriesYear,
                    seriesFacts: seriesFacts
                )
            }
            return false
        }
    }

    /// Identifies each film against `candidates` / `candidateDetails` strictly 1-to-1 (Decisions 5 & 6):
    /// 0. Film's own hand or automatic TMDB movie ID (`lockedTMDBMovieID`)
    /// 1. Parsed subtitle contained in candidate title / original title (unique 1-to-1)
    /// 2. Parsed part number against installment number in candidate title / original title (unique 1-to-1)
    /// 3. Known file duration within ±3 min / ±3% of candidate runtime (unique 1-to-1, only when `allowLengthTier`)
    /// Ambiguity in any tier leaves the film unmatched.
    public static func matchFilms(
        films: [TitleDetailMemberFilm],
        candidates: [TMDBMovieCandidate],
        candidateDetails: [String: TMDBTitleDetails] = [:],
        seriesTitles: [String] = [],
        seriesYear: Int? = nil,
        seriesFacts: PosterContentFacts? = nil,
        medianEpisodeSeconds: Double? = nil,
        episodeLikeUnitDirectories: Set<String> = [],
        allowLengthTier: Bool = true
    ) -> [String: FilmMatchResult] {
        guard !films.isEmpty else { return [:] }
        let allCandidatesByID = Dictionary(uniqueKeysWithValues: candidates.map { ($0.id, $0) })
        let eligibleCandidates = filterCandidates(
            candidates,
            seriesTitles: seriesTitles,
            seriesYear: seriesYear,
            seriesFacts: seriesFacts
        )
        let candidatesByID = Dictionary(uniqueKeysWithValues: eligibleCandidates.map { ($0.id, $0) })
        var assigned: [String: FilmMatchResult] = [:]
        var claimedIDs = Set<String>()

        // Step 0: Films that already have their own hand or automatic TMDB movie match.
        // Films carrying a TV identity (locked TV match or web series) are skipped from movie guessing (D3.3, D3.4).
        var skipMovieMatchingIDs = Set<String>()
        for film in films {
            if let locked = film.lockedTMDBMovieID, !locked.isEmpty {
                assigned[film.id] = FilmMatchResult(
                    tmdbMovieID: locked,
                    candidate: allCandidatesByID[locked],
                    details: candidateDetails[locked],
                    matchedByLength: false
                )
                claimedIDs.insert(locked)
            } else if film.lockedTMDBTVSeriesID != nil || film.isUserLocked {
                skipMovieMatchingIDs.insert(film.id)
            }
        }

        let remainingAfterLocked = films.filter { assigned[$0.id] == nil && !skipMovieMatchingIDs.contains($0.id) }
        guard !remainingAfterLocked.isEmpty, !eligibleCandidates.isEmpty else { return assigned }

        let foldedSeriesTitles = seriesTitles.map { foldForMatch($0) }.filter { !$0.isEmpty }.sorted { $0.count > $1.count }
        let foldedCandidates: [(candidate: TMDBMovieCandidate, foldedTitles: [String], foldedTails: [String], partNumbers: Set<Int>)] = eligibleCandidates.map { candidate in
            let rawTitles = [candidate.title, candidate.originalTitle].compactMap { $0 }.filter { !$0.isEmpty }
            let folded = rawTitles.map { foldForMatch($0) }
            let tails: [String] = folded.map { full in
                for prefix in foldedSeriesTitles where full.hasPrefix(prefix) && full.count > prefix.count {
                    return String(full.dropFirst(prefix.count))
                }
                return full
            }
            var parts = Set<Int>()
            for raw in rawTitles {
                parts.formUnion(extractInstallmentNumbers(from: raw, stripping: seriesTitles))
            }
            return (candidate, folded, tails, parts)
        }

        // Step 1: Subtitle containment (1-to-1 unique).
        do {
            var edges: [(filmID: String, candidateID: String)] = []
            for film in films where assigned[film.id] == nil && !skipMovieMatchingIDs.contains(film.id) {
                guard let subtitle = film.descriptor.subtitle, isUsableSubtitle(subtitle) else { continue }
                let foldedSub = foldForMatch(subtitle)
                guard !foldedSub.isEmpty else { continue }
                for item in foldedCandidates where !claimedIDs.contains(item.candidate.id) {
                    if item.foldedTitles.contains(where: { $0.contains(foldedSub) }) {
                        edges.append((film.id, item.candidate.id))
                    }
                }
            }
            resolveStrictOneToOne(edges: edges, candidatesByID: candidatesByID, candidateDetails: candidateDetails,
                                  matchedByLength: false, assigned: &assigned, claimedIDs: &claimedIDs)
        }

        // Step 2: Part number against candidate installment number (1-to-1 unique).
        do {
            var edges: [(filmID: String, candidateID: String)] = []
            for film in films where assigned[film.id] == nil && !skipMovieMatchingIDs.contains(film.id) {
                guard let part = film.descriptor.partNumber else { continue }
                for item in foldedCandidates where !claimedIDs.contains(item.candidate.id) {
                    if item.partNumbers.contains(part) {
                        edges.append((film.id, item.candidate.id))
                    }
                }
            }
            resolveStrictOneToOne(edges: edges, candidatesByID: candidatesByID, candidateDetails: candidateDetails,
                                  matchedByLength: false, assigned: &assigned, claimedIDs: &claimedIDs)
        }

        // Step 3: Length fallback against candidate runtime (1-to-1 unique), deferred until all candidate runtimes settle.
        // D3.4 vetoes: skip when TV/locked, in an episode-like unit, within ±3 min of series median episode length,
        // or when the file carries a usable subtitle that conflicts with the candidate's tail.
        if allowLengthTier {
            var edges: [(filmID: String, candidateID: String)] = []
            for film in films where assigned[film.id] == nil && !skipMovieMatchingIDs.contains(film.id) {
                guard film.file.duration > 0 else { continue }
                guard film.lockedTMDBTVSeriesID == nil, !film.isUserLocked else { continue }
                if let median = medianEpisodeSeconds, median > 0,
                   abs(film.file.duration - median) <= minimumToleranceSeconds {
                    continue
                }
                if let parent = SeriesFilmRules.parentDirectory(of: film.file.url),
                   episodeLikeUnitDirectories.contains(SeriesFilmRules.directoryKey(for: parent)) {
                    continue
                }
                let parsedFile = MediaTitleParser.parse(url: film.file.url)
                if parsedFile.episode != nil,
                   let sub = parsedFile.subfolderTitle, MediaTitleParser.weakUnitFolderLabel(sub) != nil {
                    continue
                }
                let rawSubtitle = film.descriptor.subtitle ?? parsedFile.episodeTitle
                let usableFoldedSubtitle: String? = rawSubtitle.flatMap { isUsableSubtitle($0) ? foldForMatch($0) : nil }
                for item in foldedCandidates where !claimedIDs.contains(item.candidate.id) {
                    guard let runtime = candidateDetails[item.candidate.id]?.runtimeMinutes,
                          durationsMatch(fileSeconds: film.file.duration, candidateMinutes: runtime) else { continue }
                    if let sub = usableFoldedSubtitle, !sub.isEmpty {
                        let tailMatches = item.foldedTails.contains { tail in
                            !tail.isEmpty && (tail.contains(sub) || sub.contains(tail))
                        } || item.foldedTitles.contains { $0.contains(sub) }
                        if !tailMatches { continue }
                    }
                    edges.append((film.id, item.candidate.id))
                }
            }
            resolveStrictOneToOne(edges: edges, candidatesByID: candidatesByID, candidateDetails: candidateDetails,
                                  matchedByLength: true, assigned: &assigned, claimedIDs: &claimedIDs)
        }

        return assigned
    }

    /// Returns candidate movie IDs whose full details (for runtime) are needed to resolve a length decision.
    /// Returns empty when no unmatched film or undecided outlier episode file actually needs a length decision (Decision 5).
    public static func candidateIDsNeedingRuntime(
        films: [TitleDetailMemberFilm],
        candidates: [TMDBMovieCandidate],
        existingMatches: [String: FilmMatchResult],
        candidateDetails: [String: TMDBTitleDetails],
        episodeFiles: [TitleDetailFile],
        medianEpisodeSeconds: Double?,
        seriesTitles: [String] = [],
        seriesYear: Int? = nil,
        seriesFacts: PosterContentFacts? = nil,
        limit: Int = 12
    ) -> [String] {
        let filtered = filterCandidates(
            candidates,
            seriesTitles: seriesTitles,
            seriesYear: seriesYear,
            seriesFacts: seriesFacts
        )
        guard !filtered.isEmpty else { return [] }
        let hasUnmatchedFilmWithDuration = films.contains { film in
            guard existingMatches[film.id] == nil,
                  film.lockedTMDBTVSeriesID == nil,
                  !film.isUserLocked,
                  film.file.duration > 0 else { return false }
            if let median = medianEpisodeSeconds, median > 0,
               abs(film.file.duration - median) <= minimumToleranceSeconds {
                return false
            }
            return true
        }
        let hasOutlierEpisodeFile: Bool = {
            guard let median = medianEpisodeSeconds, median > 0 else { return false }
            let threshold = filmLengthThreshold(medianEpisodeSeconds: median)
            return episodeFiles.contains { file in
                file.manualPlacement == nil && !TitleDetailFormat.isRange(file) && file.duration >= threshold
            }
        }()
        guard hasUnmatchedFilmWithDuration || hasOutlierEpisodeFile else { return [] }
        let claimed = Set(existingMatches.values.map(\.tmdbMovieID))
        var needed: [String] = []
        for candidate in filtered where !claimed.contains(candidate.id) && candidateDetails[candidate.id] == nil {
            needed.append(candidate.id)
            if needed.count >= limit { break }
        }
        return needed
    }

    /// Ambiguity belongs to the original season, before runtime or title filters discard rows.
    static func unambiguousSpecials(_ episodes: [TMDBEpisodeDetails]) -> [TMDBEpisodeDetails] {
        let counts = Dictionary(episodes.map { ($0.number, 1) }, uniquingKeysWith: +)
        return episodes.filter { counts[$0.number] == 1 }
    }

    /// Runs the length fallback rule (Decision 3) across episode files that have no manual placement:
    /// - Files with duration ≥ max(60 min, 2.2 × median episode length) matching a unique unclaimed candidate film
    ///   are promoted to `剧场版` with `.byLengthFilm` (only when `allowFilmLengthTier` is true).
    /// - Remaining undecided files (`episode == nil && fractionalEpisode == nil && !isSpecialGroupMember`) with known
    ///   duration matching a unique unclaimed TMDB Season 0 runtime (not within ±3 min of regular episode length)
    ///   are promoted to `特别篇` with `.byLengthSpecial`.
    public static func classifyByLength(
        episodeFiles: [TitleDetailFile],
        existingFilmMatches: [String: FilmMatchResult],
        movieCandidates: [TMDBMovieCandidate],
        movieDetails: [String: TMDBTitleDetails],
        season0Episodes: [TMDBEpisodeDetails],
        claimedSpecialNumbers: Set<Int>,
        medianEpisodeSeconds: Double?,
        seriesTitles: [String],
        seriesYear: Int? = nil,
        seriesFacts: PosterContentFacts? = nil,
        allowFilmLengthTier: Bool = true,
        folderLabel: (URL) -> String = defaultFolderDisplayLabel(for:)
    ) -> LengthClassificationResult {
        var remainingEpisodes = episodeFiles
        var promotedFilms: [TitleDetailMemberFilm] = []
        var promotedFilmMatches: [String: FilmMatchResult] = [:]
        var promotedSpecialMatches: [Int64: TMDBEpisodeDetails] = [:]

        // 1. Film promotion by length (gated on Rule B candidate filtering and settled candidate runtimes).
        let filteredCandidates = filterCandidates(
            movieCandidates,
            seriesTitles: seriesTitles,
            seriesYear: seriesYear,
            seriesFacts: seriesFacts
        )
        if allowFilmLengthTier, let median = medianEpisodeSeconds, median > 0, !filteredCandidates.isEmpty {
            let threshold = filmLengthThreshold(medianEpisodeSeconds: median)
            let claimedMovieIDs = Set(existingFilmMatches.values.map(\.tmdbMovieID))
            let eligibleCandidates = filteredCandidates.filter { !claimedMovieIDs.contains($0.id) }
            let candidatesByID = Dictionary(uniqueKeysWithValues: eligibleCandidates.map { ($0.id, $0) })

            var filmEdges: [(fileID: Int64, candidateID: String)] = []
            for file in remainingEpisodes {
                guard file.manualPlacement == nil,
                      !TitleDetailFormat.isRange(file),
                      file.duration >= threshold else { continue }
                for candidate in eligibleCandidates {
                    guard let runtime = movieDetails[candidate.id]?.runtimeMinutes,
                          durationsMatch(fileSeconds: file.duration, candidateMinutes: runtime) else { continue }
                    filmEdges.append((file.id, candidate.id))
                }
            }

            let resolvedFilmPairs = resolveStrictUniquePairs(filmEdges)
            if !resolvedFilmPairs.isEmpty {
                let episodeMinutes = max(1, Int((median / 60.0).rounded()))
                var keptEpisodes: [TitleDetailFile] = []
                keptEpisodes.reserveCapacity(remainingEpisodes.count)
                for file in remainingEpisodes {
                    if let candidateID = resolvedFilmPairs[file.id], let candidate = candidatesByID[candidateID] {
                        let fileMinutes = max(1, Int((file.duration / 60.0).rounded()))
                        let note = TitleDetailPlacementNote.byLengthFilm(
                            folderLabel: folderLabel(file.url),
                            fileMinutes: fileMinutes,
                            episodeMinutes: episodeMinutes
                        )
                        let updatedFile = file.updating(
                            season: .some(nil),
                            seasonEnd: .some(nil),
                            episode: .some(nil),
                            episodeEnd: .some(nil),
                            isSpecial: false,
                            fractionalEpisode: .some(nil),
                            placementNote: .some(note)
                        )
                        let filmID = "film-length:\(file.id)"
                        let descriptor = SeriesFilmRules.parseFilmDescriptor(from: file.url, seriesTitles: seriesTitles)
                        let film = TitleDetailMemberFilm(
                            id: filmID,
                            file: updatedFile,
                            placementNote: note,
                            descriptor: descriptor
                        )
                        promotedFilms.append(film)
                        promotedFilmMatches[filmID] = FilmMatchResult(
                            tmdbMovieID: candidate.id,
                            candidate: candidate,
                            details: movieDetails[candidate.id],
                            matchedByLength: true
                        )
                    } else {
                        keptEpisodes.append(file)
                    }
                }
                remainingEpisodes = keptEpisodes
            }
        }

        // 2. Special promotion by length for undecided non-special files.
        if !season0Episodes.isEmpty {
            let eligibleSpecials = unambiguousSpecials(season0Episodes).filter { ep in
                guard !claimedSpecialNumbers.contains(ep.number),
                      let runtime = ep.runtimeMinutes, runtime > 0 else { return false }
                if let median = medianEpisodeSeconds, median > 0 {
                    let epSeconds = Double(runtime) * 60.0
                    if abs(epSeconds - median) <= minimumToleranceSeconds { return false }
                }
                return true
            }
            if !eligibleSpecials.isEmpty {
                let specialsByNumber = Dictionary(uniqueKeysWithValues: eligibleSpecials.map { ($0.number, $0) })
                var specialEdges: [(fileID: Int64, episodeNumber: Int)] = []
                for file in remainingEpisodes {
                    guard file.manualPlacement == nil,
                          !file.isSpecialGroupMember,
                          file.episode == nil,
                          file.fractionalEpisode == nil,
                          !TitleDetailFormat.isRange(file),
                          file.duration > 0 else { continue }
                    for ep in eligibleSpecials {
                        guard let runtime = ep.runtimeMinutes,
                              durationsMatch(fileSeconds: file.duration, candidateMinutes: runtime) else { continue }
                        specialEdges.append((file.id, ep.number))
                    }
                }
                let resolvedSpecials = resolveStrictUniquePairs(specialEdges)
                if !resolvedSpecials.isEmpty {
                    let episodeMinutes = medianEpisodeSeconds.map { max(1, Int(($0 / 60.0).rounded())) } ?? 0
                    remainingEpisodes = remainingEpisodes.map { file in
                        guard let epNumber = resolvedSpecials[file.id], let ep = specialsByNumber[epNumber] else { return file }
                        promotedSpecialMatches[file.id] = ep
                        let fileMinutes = max(1, Int((file.duration / 60.0).rounded()))
                        let note = TitleDetailPlacementNote.byLengthSpecial(
                            folderLabel: folderLabel(file.url),
                            fileMinutes: fileMinutes,
                            episodeMinutes: episodeMinutes,
                            matchedName: ep.name
                        )
                        return file.updating(
                            season: .some(0),
                            seasonEnd: .some(nil),
                            episode: .some(nil),
                            episodeEnd: .some(nil),
                            isSpecial: true,
                            placementNote: .some(note)
                        )
                    }
                }
            }
        }

        return LengthClassificationResult(
            episodeFiles: remainingEpisodes,
            promotedFilms: promotedFilms,
            promotedFilmMatches: promotedFilmMatches,
            promotedSpecialMatches: promotedSpecialMatches
        )
    }

    /// Sorts films by release date, then parsed part number, then display title (Decisions 5, 10; UI spec).
    public static func sortFilms(
        _ films: [TitleDetailMemberFilm],
        matches: [String: FilmMatchResult],
        movieDetails: [String: TMDBTitleDetails] = [:],
        displayTitle: (TitleDetailMemberFilm, FilmMatchResult?) -> String
    ) -> [TitleDetailMemberFilm] {
        func releaseDateKey(for film: TitleDetailMemberFilm) -> String? {
            let match = matches[film.id]
            let details = match?.details ?? (match?.tmdbMovieID).flatMap { movieDetails[$0] }
            if let date = details?.releaseDate?.trimmingCharacters(in: .whitespacesAndNewlines), !date.isEmpty {
                return date
            }
            if let date = match?.candidate?.releaseDate?.trimmingCharacters(in: .whitespacesAndNewlines), !date.isEmpty {
                return date
            }
            if let year = film.matchedYear, year > 0 {
                return String(format: "%04d-99-99", year)
            }
            return nil
        }

        return films.sorted { lhs, rhs in
            let lDate = releaseDateKey(for: lhs)
            let rDate = releaseDateKey(for: rhs)
            if lDate != rDate {
                switch (lDate, rDate) {
                case let (a?, b?): return a < b
                case (_?, nil): return true
                case (nil, _?): return false
                default: break
                }
            }
            let lPart = lhs.descriptor.partNumber
            let rPart = rhs.descriptor.partNumber
            if lPart != rPart {
                switch (lPart, rPart) {
                case let (a?, b?): return a < b
                case (_?, nil): return true
                case (nil, _?): return false
                default: break
                }
            }
            let lTitle = displayTitle(lhs, matches[lhs.id])
            let rTitle = displayTitle(rhs, matches[rhs.id])
            let cmp = lTitle.localizedStandardCompare(rTitle)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return lhs.id < rhs.id
        }
    }

    /// Human-readable folder label for length-placement tooltips (e.g. `S01` → `第 1 季`).
    public static func defaultFolderDisplayLabel(for url: URL) -> String {
        let parent = url.deletingLastPathComponent().lastPathComponent
        if let season = MediaTitleParser.seasonNumber(ofFolderName: parent) {
            return TitleDetailText.season(season)
        }
        let trimmed = parent.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? TitleDetailText.unnumbered : trimmed
    }

    // MARK: Private helpers

    private static let traditionalToSimplified = StringTransform("Hant-Hans")

    private static let chinesePartRegex = try! NSRegularExpression(
        pattern: #"第\s*([0-9]{1,2}|[一二两三四五六七八九十]{1,3})\s*[部篇集话回卷章]"#  // l10n-ignore: title matching vocabulary, never shown
    )
    private static let romanTokenRegex = try! NSRegularExpression(
        pattern: #"(?:^|[\s:：\-–—/·・、(\[（【「『])(x|ix|viii|vii|vi|v|iv|iii|ii|i)(?=$|[\s:：\-–—/·・、)\]）】」』\p{Han}\p{Hiragana}\p{Katakana}])"#,  // l10n-ignore: parsing regex
        options: [.caseInsensitive]
    )
    private static let arabicPartRegex = try! NSRegularExpression(
        pattern: #"(?:^|[\s:：\-–—/·・、(\[（【「『#])0*([1-9]|1[0-9]|20)(?=$|[\s:：\-–—/·・、)\]）】」』])"#  // l10n-ignore: parsing regex
    )
    private static let unicodeRomanScalars: [Character: Int] = [
        "Ⅰ": 1, "Ⅱ": 2, "Ⅲ": 3, "Ⅳ": 4, "Ⅴ": 5, "Ⅵ": 6, "Ⅶ": 7, "Ⅷ": 8, "Ⅸ": 9, "Ⅹ": 10,
        "ⅰ": 1, "ⅱ": 2, "ⅲ": 3, "ⅳ": 4, "ⅴ": 5, "ⅵ": 6, "ⅶ": 7, "ⅷ": 8, "ⅸ": 9, "ⅹ": 10,
    ]
    private static let romanValues: [String: Int] = [
        "i": 1, "ii": 2, "iii": 3, "iv": 4, "v": 5, "vi": 6, "vii": 7, "viii": 8, "ix": 9, "x": 10,
    ]
    private static let chineseDigits: [Character: Int] = [
        "零": 0, "一": 1, "二": 2, "两": 2, "三": 3, "四": 4, "五": 5, "六": 6, "七": 7, "八": 8, "九": 9,  // l10n-ignore: title matching vocabulary, never shown
    ]

    private static func foldForMatch(_ text: String) -> String {
        var folded = text.precomposedStringWithCompatibilityMapping.lowercased()
        let hasHanzi = folded.unicodeScalars.contains {
            (0x3400...0x4DBF).contains($0.value)
                || (0x4E00...0x9FFF).contains($0.value)
                || (0xF900...0xFAFF).contains($0.value)
                || (0x20000...0x2FA1F).contains($0.value)
        }
        if hasHanzi {
            folded = folded.applyingTransform(traditionalToSimplified, reverse: false) ?? folded
        }
        var out = ""
        for ch in folded where ch.isLetter || ch.isNumber {
            out.append(ch)
        }
        return out
    }

    private static let opaqueTechnicalLabelRegex = try! NSRegularExpression(
        pattern: #"^(?:disc|disk|cd|bd|dvd|vol|volume|track|file|video|clip|title|movie|film|part|pt|ep|episode|vts|m2ts)[_\-\s]*0*[0-9]{1,4}$"#,  // l10n-ignore: filename vocabulary
        options: [.caseInsensitive]
    )

    private static func isUsableSubtitle(_ subtitle: String) -> Bool {
        let trimmed = subtitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let range = NSRange(trimmed.startIndex..., in: trimmed)
        if opaqueTechnicalLabelRegex.firstMatch(in: trimmed, range: range) != nil {
            return false
        }
        let folded = foldForMatch(trimmed)
        guard !folded.isEmpty, !folded.allSatisfy({ $0.isASCII && $0.isNumber }) else { return false }
        let hasCJK = folded.unicodeScalars.contains {
            (0x3040...0x30FF).contains($0.value)
                || (0x3400...0x4DBF).contains($0.value)
                || (0x4E00...0x9FFF).contains($0.value)
                || (0xAC00...0xD7AF).contains($0.value)
        }
        return hasCJK ? folded.count >= 2 : folded.count >= 3
    }

    /// Extracts candidate installment numbers (1...20) from a TMDB movie title after removing the series title prefix.
    static func extractInstallmentNumbers(from rawTitle: String, stripping seriesTitles: [String]) -> Set<Int> {
        var work = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        // Capture Unicode Roman numerals BEFORE NFKC folding (NFKC splits Ⅰ -> I, Ⅱ -> II).
        var found = Set<Int>()
        for ch in work {
            if let value = unicodeRomanScalars[ch] { found.insert(value) }
        }
        // Strip series title prefix (sorted longest-first) so numbers inside the series name itself are ignored.
        let lowerSeries = seriesTitles
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .sorted { $0.count > $1.count }
        for series in lowerSeries {
            if work.lowercased().hasPrefix(series.lowercased()), work.count > series.count {
                work = String(work.dropFirst(series.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
        }
        let folded = work.precomposedStringWithCompatibilityMapping
        let range = NSRange(folded.startIndex..., in: folded)
        for match in chinesePartRegex.matches(in: folded, range: range) {
            if let r = Range(match.range(at: 1), in: folded), let value = parseChineseOrArabic(String(folded[r])) {
                found.insert(value)
            }
        }
        for match in romanTokenRegex.matches(in: folded, range: range) {
            if let r = Range(match.range(at: 1), in: folded), let value = romanValues[folded[r].lowercased()] {
                found.insert(value)
            }
        }
        for match in arabicPartRegex.matches(in: folded, range: range) {
            if let r = Range(match.range(at: 1), in: folded), let value = Int(folded[r]) {
                found.insert(value)
            }
        }
        return found
    }

    private static func parseChineseOrArabic(_ text: String) -> Int? {
        if let n = Int(text), (1...20).contains(n) { return n }
        guard text.allSatisfy({ chineseDigits[$0] != nil || $0 == "十" }) else { return nil }  // l10n-ignore: title matching vocabulary, never shown
        if let ten = text.firstIndex(of: "十") {  // l10n-ignore: title matching vocabulary, never shown
            let tens = text[..<ten], ones = text[text.index(after: ten)...]
            guard tens.count <= 1, ones.count <= 1, !ones.contains("十") else { return nil }  // l10n-ignore: title matching vocabulary, never shown
            let value = (tens.first.flatMap { chineseDigits[$0] } ?? 1) * 10 + (ones.first.flatMap { chineseDigits[$0] } ?? 0)
            return (1...20).contains(value) ? value : nil
        }
        guard text.count == 1, let value = chineseDigits[text.first!], (1...20).contains(value) else { return nil }
        return value
    }

    private static func resolveStrictOneToOne(
        edges: [(filmID: String, candidateID: String)],
        candidatesByID: [String: TMDBMovieCandidate],
        candidateDetails: [String: TMDBTitleDetails],
        matchedByLength: Bool,
        assigned: inout [String: FilmMatchResult],
        claimedIDs: inout Set<String>
    ) {
        let pairs = resolveStrictUniquePairs(edges)
        for (filmID, candidateID) in pairs {
            guard assigned[filmID] == nil, !claimedIDs.contains(candidateID),
                  let candidate = candidatesByID[candidateID] else { continue }
            assigned[filmID] = FilmMatchResult(
                tmdbMovieID: candidateID,
                candidate: candidate,
                details: candidateDetails[candidateID],
                matchedByLength: matchedByLength
            )
            claimedIDs.insert(candidateID)
        }
    }

    static func resolveStrictUniquePairs<Left: Hashable, Right: Hashable>(
        _ edges: [(Left, Right)]
    ) -> [Left: Right] {
        guard !edges.isEmpty else { return [:] }
        var byLeft: [Left: Set<Right>] = [:]
        for (left, right) in edges {
            byLeft[left, default: []].insert(right)
        }
        var byRight: [Right: [Left]] = [:]
        for (left, rights) in byLeft where rights.count == 1 {
            if let only = rights.first {
                byRight[only, default: []].append(left)
            }
        }
        var result: [Left: Right] = [:]
        for (right, lefts) in byRight where lefts.count == 1 {
            result[lefts[0]] = right
        }
        return result
    }
}
