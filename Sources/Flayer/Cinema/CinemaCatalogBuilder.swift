import Foundation

/// A value projection, never an indexer or a playback service. Availability influences
/// which copy to open, not the identity used to save the user's pins and overrides.
enum CinemaCatalogBuilder {
    static func build(_ input: CinemaCatalogInput, filter: CinemaFilter = CinemaFilter(),
                      persistHistory: Bool = true,
                      preferLocalSourceOverRemote: Bool = true) -> CinemaHomeSnapshot {
        let sources = Dictionary(input.sources.map { ($0.id, $0) }, uniquingKeysWith: { _, newer in newer })
        let grouped = groups(input, sources: sources, persistHistory: persistHistory,
                             preferLocalSourceOverRemote: preferLocalSourceOverRemote)
        let titles = grouped.compactMap { key, rows in
            makeTitle(key, rows: rows, preference: input.preferences[key])
        }
        let folded = foldCollections(titles, preferences: input.preferences)
        let all = filtered(folded, by: filter)
        let recent = filter.sortOrder == .recentlyAdded ? all : ordered(all, by: .recentlyAdded)
        let live = ordered(recent.filter { matches($0, scope: .continueWatching) }, by: .recentlyPlayed)

        var hero: [CinemaHeroItem] = []
        var seen = Set<String>()
        func addCandidates(_ candidates: [CinemaTitle]) {
            guard hero.count < 5 else { return }
            for title in candidates where title.isAvailable && seen.insert(title.id).inserted {
                hero.append(CinemaHeroItem(title: title))
                if hero.count == 5 { break }
            }
        }
        addCandidates(live)
        let illustrated = recent.filter { $0.posterURL != nil }
        addCandidates(illustrated.filter(\.inMyList))
        addCandidates(illustrated)
        addCandidates(recent)
        return CinemaHomeSnapshot(heroCandidates: hero, continueWatching: live,
                                  shelves: shelves(recent, live: live, sources: sources), allTitles: all)
    }

    /// Used for both the uncapped shelf and its poster-wall filter; entry-level predicates also admit mixed titles.
    static func matches(_ title: CinemaTitle, scope: CinemaShelfScope) -> Bool {
        switch scope {
        case .continueWatching: title.isAvailable && inProgress(title)
        case .creatorPicks: title.entries.contains { $0.creator != nil }
        case .vodPicks: title.entries.contains { $0.vod != nil }
        }
    }

    /// Re-filter a complete snapshot without querying the database, resolving sources,
    /// or parsing filenames again.
    static func filtered(_ titles: [CinemaTitle], by filter: CinemaFilter, shelfScope: CinemaShelfScope? = nil) -> [CinemaTitle] {
        let terms = CinemaCategorizer.searchTerms(filter.query)
        let genre = filter.genre.map(CinemaCategorizer.genreKey)
        let result = titles.filter { title in
            if let shelfScope, !matches(title, scope: shelfScope) { return false }
            if let category = filter.category, category != title.category { return false }
            if let genre, !title.genres.contains(where: { CinemaCategorizer.genreKey($0) == genre }) { return false }
            return CinemaCategorizer.matches(title, terms: terms)
        }
        return ordered(result, by: filter.sortOrder)
    }

    private static func ordered(_ titles: [CinemaTitle], by order: CinemaSortOrder) -> [CinemaTitle] {
        titles.sorted { lhs, rhs in
            switch order {
            case .recentlyAdded:
                if lhs.addedAt != rhs.addedAt { return lhs.addedAt > rhs.addedAt }
            case .recentlyPlayed:
                let a = lhs.lastPlayedAt ?? .distantPast, b = rhs.lastPlayedAt ?? .distantPast
                if a != b { return a > b }
            case .year:
                let a = lhs.year ?? Int.min, b = rhs.year ?? Int.min
                if a != b { return a > b }
            case .title: break
            }
            return byName(lhs, rhs)
        }
    }

    private static func byName(_ lhs: CinemaTitle, _ rhs: CinemaTitle) -> Bool {
        let comparison = lhs.title.compare(rhs.title, options: [.numeric, .caseInsensitive, .widthInsensitive])
        return comparison == .orderedSame ? lhs.id < rhs.id : comparison == .orderedAscending
    }

    // MARK: Identity and availability

    private struct Row {
        let entry: CinemaEntry
        let evidence: CinemaCategorizer.Evidence
        let series: Bool
        let rank: Int
        let fallback: String
        let provider: String?

        init(_ entry: CinemaEntry, source: CinemaSource?, preferLocal: Bool = true) {
            self.entry = entry
            let facts = CinemaCategorizer.evidence(for: entry)
            evidence = facts
            let episodic = entry.isFilm.map { !$0 } ??
                (entry.season != nil || entry.episode != nil || facts.category == .series)
            series = episodic
            if preferLocal {
                switch source?.kind {
                case .localFolder: rank = 0
                case .removableVolume: rank = 1
                case .mountedShare: rank = 2
                default: rank = 3
                }
            } else {
                switch source?.kind {
                case .webDAV, .quarkFS, .oneDrive, .googleDrive: rank = 0
                case .mountedShare: rank = 1
                case .localFolder: rank = 2
                case .removableVolume: rank = 3
                default: rank = 4
                }
            }
            // Curated snapshots never become file playback candidates on a name match.
            if entry.vod != nil || entry.creator != nil {
                fallback = "curated:" + entry.id
                provider = nil
                return
            }
            let kind = episodic ? "series:" : "film:"
            let base = CinemaCatalogBuilder.nonEmpty(entry.identityKey) ?? MediaTitleParser.titleKey(
                title: SeriesFilmRules.foldForComparison(entry.title), year: entry.year
            )
            fallback = base.isEmpty ? "entry:" + entry.id : kind + "key:" + base
            provider = CinemaCatalogBuilder.nonEmpty(entry.providerID).map { kind + "provider:" + $0 }
        }

        static func preferred(_ lhs: Row, _ rhs: Row) -> Bool {
            if lhs.entry.isAvailable != rhs.entry.isAvailable { return lhs.entry.isAvailable }
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            return lhs.entry.id < rhs.entry.id
        }
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let clean = value?.trimmingCharacters(in: .whitespacesAndNewlines), !clean.isEmpty else { return nil }
        return clean
    }

    private static func groups(_ input: CinemaCatalogInput, sources: [String: CinemaSource],
                               persistHistory: Bool,
                               preferLocalSourceOverRemote: Bool = true) -> [String: [Row]] {
        var known: [String: Set<String>] = [:]
        var unique: [String: Row] = [:]
        for var entry in input.entries where !input.excludedIDs.contains(entry.id) {
            let source = entry.sourceID.flatMap { sources[$0] }
            if entry.sourceID != nil && source?.isOnline != true {
                if let source, source.kind == .removableVolume {
                    entry.availability = .offlineVolume(volumeName: source.volumeName ?? source.name)
                } else { entry.isAvailable = false }
            }
            if !persistHistory {
                entry.resumePosition = 0
                entry.watched = false
                entry.watchProgress = nil
                entry.lastPlayedAt = nil
            }
            let row = Row(entry, source: source, preferLocal: preferLocalSourceOverRemote)
            if let old = unique[entry.id], !Row.preferred(row, old) { continue }
            unique[entry.id] = row
        }
        for row in unique.values {
            if let provider = row.provider { known[row.fallback, default: []].insert(provider) }
        }
        // An unmatched copy can join a single known identity, but cannot bridge two
        // distinct matched movies with the same title and year.
        return Dictionary(grouping: unique.values) { row in
            if let provider = row.provider { return provider }
            if let matches = known[row.fallback], matches.count == 1, let only = matches.first { return only }
            return row.fallback
        }
    }

    // MARK: Per-episode copies and live history

    private struct Unit: Hashable {
        let season: Int?
        let episode: Int?
        let unknown: String?

        init(_ row: Row) {
            season = row.series ? (row.entry.season ?? 1) : nil
            episode = row.series ? row.entry.episode.flatMap { $0 > 0 ? $0 : nil } : nil
            // Specials without an episode number are not interchangeable files.
            unknown = row.series && episode == nil ? row.entry.id : nil
        }
    }

    private static func isResumable(_ entry: CinemaEntry) -> Bool {
        if entry.resumePosition > 0 {
            return entry.isResumable
        }
        guard !entry.watched, let progress = entry.watchProgress else { return false }
        return progress > 0 && progress < 1
    }

    private static func progress(_ entry: CinemaEntry) -> Double? {
        if isResumable(entry) {
            if entry.duration > 0 && entry.resumePosition > 0 { return entry.resumePosition / entry.duration }
            if let fraction = entry.watchProgress, fraction > 0 && fraction < 1 { return fraction }
            return 0 // resumable but unknown duration
        }
        return entry.watched || entry.watchProgress == 1 ? 1 : nil
    }

    private static func inProgress(_ title: CinemaTitle) -> Bool {
        guard let watched = title.watchProgress else { return false }
        return (watched > 0 && watched < 1) || (watched == 0 && title.entries.contains(where: isResumable))
    }

    private static func makeTitle(_ id: String, rows: [Row], preference: CinemaTitlePreference?) -> CinemaTitle? {
        let sorted = rows.sorted {
            let x = $0.entry, y = $1.entry
            if (x.season ?? 1) != (y.season ?? 1) { return (x.season ?? 1) < (y.season ?? 1) }
            if x.episode != y.episode { return (x.episode ?? Int.max) < (y.episode ?? Int.max) }
            return Row.preferred($0, $1)
        }
        guard let first = sorted.first else { return nil }

        let entries = sorted.map(\.entry)
        var playback: [Unit: CinemaEntry] = [:]
        var latest: [Unit: CinemaEntry] = [:]
        var units: [Unit] = []
        for row in sorted {
            let entry = row.entry, unit = Unit(row)
            if playback[unit] == nil {
                playback[unit] = entry
                units.append(unit)
            }
            if entry.lastPlayedAt != nil || progress(entry) != nil {
                if let old = latest[unit], (old.lastPlayedAt ?? .distantPast) >= (entry.lastPlayedAt ?? .distantPast) {
                    continue
                }
                latest[unit] = entry
            }
        }
        // Resume the right episode even when the best available copy is on a
        // different source. Never assign E01's history to E02.
        let available = units.filter { playback[$0]?.isAvailable == true }
        let candidates = available.isEmpty ? units : available
        let resume = candidates.filter { latest[$0].map(isResumable) == true }.max {
            (latest[$0]?.lastPlayedAt ?? .distantPast) < (latest[$1]?.lastPlayedAt ?? .distantPast)
        }
        let target = resume ?? candidates.first(where: { latest[$0].flatMap(progress) != 1 }) ?? candidates.first
        let primary = target.flatMap { playback[$0] } ?? first.entry
        let category = preference?.category ?? sorted.max { $0.evidence.rank < $1.evidence.rank }?.evidence.category
            ?? first.evidence.category
        var title = CinemaTitle(id: id, title: first.entry.title, year: entries.compactMap(\.year).first,
                                category: category, genres: genres(entries), entries: entries,
                                primaryEntryID: primary.isAvailable ? primary.id : nil)
        title.posterURL = entries.compactMap(\.posterURL).first
        title.overview = entries.compactMap(\.overview).first
        title.customCategory = preference?.customCategory
        title.isPinned = preference?.isPinned ?? false
        title.tags = preference?.tags ?? []
        title.isFavorite = entries.contains(where: \.isFavorite)
        title.excludesFavoriteFromMyList = preference?.exclusion(for: title)
        title.addedAt = entries.map(\.addedAt).max() ?? first.entry.addedAt
        title.lastPlayedAt = entries.compactMap(\.lastPlayedAt).max()
        title.watchProgress = resume.flatMap { latest[$0] }.flatMap(progress)
        if units.allSatisfy({ latest[$0].flatMap(progress) == 1 }) { title.watchProgress = 1 }
        title.badges = CinemaCategorizer.badges(for: primary)
        return title
    }

    private static func genres(_ entries: [CinemaEntry]) -> [CinemaGenre] {
        var seen = Set<String>()
        return entries.flatMap(\.genres).filter {
            let key = CinemaCategorizer.genreKey($0)
            return !key.isEmpty && seen.insert(key).inserted
        }
    }

    // MARK: Collection cards

    private static func foldCollections(_ titles: [CinemaTitle],
                                        preferences: [String: CinemaTitlePreference]) -> [CinemaTitle] {
        var eligible: [String: [CinemaTitle]] = [:]
        var result: [CinemaTitle] = []
        for title in titles {
            let ids = Set(title.entries.flatMap(\.collectionIDs).compactMap(nonEmpty))
            guard ids.count == 1, let id = ids.first, title.category != .series,
                  title.entries.allSatisfy({ entry in
                      entry.vod == nil && entry.creator == nil && entry.isFilm != false &&
                      entry.episode == nil && entry.season == nil
                  }) else {
                result.append(title)
                continue
            }
            eligible[id, default: []].append(title)
        }
        for (id, films) in eligible {
            guard films.count > 1 else { result.append(contentsOf: films); continue }
            let parts = films.sorted { lhs, rhs in
                let a = lhs.year ?? Int.max, b = rhs.year ?? Int.max
                return a == b ? byName(lhs, rhs) : a < b
            }
            let entries = parts.flatMap(\.entries)
            let available = parts.filter(\.isAvailable)
            let pool = available.isEmpty ? parts : available
            let active = ordered(pool.filter(inProgress), by: .recentlyPlayed).first
            let target = active ?? pool.first(where: { $0.watchProgress != 1 }) ?? pool[0]
            let name = entries.flatMap(\.collectionNames).compactMap(nonEmpty).first ?? parts[0].title
            let key = "collection:" + id
            let preference = preferences[key]
            var tile = CinemaTitle(id: key, title: name, year: parts[0].year,
                                   category: preference?.category ?? .collection, genres: genres(entries),
                                   entries: entries, primaryEntryID: target.primaryEntryID)
            tile.memberFilms = parts
            tile.customCategory = preference?.customCategory
            tile.isPinned = preference?.isPinned ?? parts.contains(where: \.isPinned)
            tile.isFavorite = parts.contains(where: \.isFavorite)
            tile.excludesFavoriteFromMyList = preference?.exclusion(for: tile)
            if tile.excludesFavoriteFromMyList == nil, tile.isFavorite,
               !parts.contains(where: { $0.isFavorite && $0.excludesFavoriteFromMyList != true }) {
                tile.excludesFavoriteFromMyList = true
            }
            tile.tags = Array(Set((preference?.tags ?? []) + parts.flatMap(\.tags))).sorted()
            tile.posterURL = parts.compactMap(\.posterURL).first
            tile.addedAt = parts.map(\.addedAt).max() ?? target.addedAt
            tile.lastPlayedAt = parts.compactMap(\.lastPlayedAt).max()
            tile.watchProgress = active?.watchProgress
            if parts.allSatisfy({ $0.watchProgress == 1 }) { tile.watchProgress = 1 }
            tile.badges = [HomeCaption.collection(count: parts.count).text] + target.badges
            result.append(tile)
        }
        return result
    }

    // MARK: Rows

    private static func shelves(_ titles: [CinemaTitle], live: [CinemaTitle], sources: [String: CinemaSource]) -> [CinemaShelf] {
        var shelves: [CinemaShelf] = []
        func append(_ id: String, _ label: String, _ items: [CinemaTitle], kind: CinemaShelfKind? = nil) {
            guard !items.isEmpty else { return }
            shelves.append(CinemaShelf(id: id, title: label, titles: items, kind: kind))
        }
        append("continueWatching", FL("继续观看"), live)
        append("myList", FL("我的片单"), titles.filter(\.inMyList))
        append("recentlyAdded", FL("最近添加"), titles)
        append("movies", CinemaMediaCategory.movie.shelfTitle, titles.filter { $0.category == .movie })
        append("series", CinemaMediaCategory.series.shelfTitle, titles.filter { $0.category == .series })
        append("anime", FL("动漫"), titles.filter { $0.category == .anime })
        append("collections", CinemaMediaCategory.collection.shelfTitle, titles.filter { $0.category == .collection })
        append("creatorPicks", FL("创作者精选"), titles.filter { matches($0, scope: .creatorPicks) })
        append("vodPicks", FL("点播精选"), titles.filter { matches($0, scope: .vodPicks) })
        append("unwatched", FL("未观看"), titles.filter { title in
            title.lastPlayedAt == nil && !title.entries.contains { progress($0) != nil }
        })

        // Index once by unique category and source; a 100-episode show contributes
        // exactly one tile to each matching shelf, never 100 copies.
        var byGenre: [String: [CinemaTitle]] = [:], labels: [String: String] = [:]
        var bySource: [String: [CinemaTitle]] = [:]
        for title in titles {
            for genre in title.genres {
                let key = CinemaCategorizer.genreKey(genre)
                if labels[key] == nil { labels[key] = CinemaCategorizer.genreName(genre) }
                byGenre[key, default: []].append(title)
            }
            for sourceID in Set(title.entries.compactMap(\.sourceID)) {
                bySource[sourceID, default: []].append(title)
            }
        }
        for key in byGenre.keys.sorted() {
            guard let items = byGenre[key], items.count >= 2, let name = labels[key] else { continue }
            append("genre:" + key, name, items, kind: .genre(id: key, name: name))
        }
        for id in bySource.keys.sorted() {
            guard let items = bySource[id], let source = sources[id], let name = nonEmpty(source.name) else { continue }
            append("source:" + id, name, items, kind: .source(id: id, name: name, kind: source.kind))
        }
        return shelves
    }
}
