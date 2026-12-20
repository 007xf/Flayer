import Foundation

extension TMDBClient {
    /// Automatic wall selection is deliberately stricter than an interactive candidate search.
    /// An exact corroborating title (incl. instalment) and the best year evidence must point to one
    /// provider identity. A competing identity without a poster still counts as a competitor.
    struct CatalogCandidates {
        private struct Entry { let yearDistance: Int; let seasonMatch: Bool; let choice: Chosen? }
        private let query: ArtworkQuery
        private let asked: [ArtworkTitleForm]
        private var entries: [String: Entry] = [:]
        private var incomplete = false
        init(query: ArtworkQuery) { self.query = query; asked = query.titles.map(ArtworkTitleMatcher.form(of:)) }
        private static func better(_ a: Entry, _ b: Entry) -> Bool {
            a.seasonMatch != b.seasonMatch ? a.seasonMatch : a.yearDistance < b.yearDistance
        }
        mutating func add(_ rows: [Any], media: Media) {
            guard rows.count <= 100 else { incomplete = true; return }
            for case let row as [String: Any] in rows {
                guard let id = ArtworkJSON.int(row["id"]), id > 0, ArtworkJSON.bool(row["adult"]) != true else { continue }
                if let trusted = query.providerIDs["tmdb"], trusted != String(id) { continue }
                let names = (media == .movie ? ["title","original_title"] : ["name","original_name"]).compactMap {
                    ArtworkJSON.string(row[$0]).flatMap { $0.count <= 160 ? $0 : nil }
                }.map(ArtworkTitleMatcher.form(of:))
                let year = ArtworkJSON.year(row[media == .movie ? "release_date" : "first_air_date"])
                guard ArtworkTitleMatcher.yearAgrees(query.year, year, series: media == .tv) else { continue }
                var eligible = false, seasonMatch = false
                for a in asked where !a.core.isEmpty {
                    for b in names where a.core == b.core {
                        if let cmp = ArtworkTitleMatcher.compare(a, b), cmp.similarity == 1 {
                            eligible = true; seasonMatch = seasonMatch || cmp.seasonMatches
                        }
                    }
                }
                guard eligible else { continue }
                let distance = query.year.flatMap { q in year.map { abs(q - $0) } } ?? Int.max
                let candidate = Entry(yearDistance: distance, seasonMatch: seasonMatch,
                                      choice: TMDBClient.choose(from: [row], for: query, media: media))
                let identity = (media == .movie ? "movie:" : "tv:") + String(id)
                if let old = entries[identity] {
                    if Self.better(candidate, old) { entries[identity] = candidate }
                    else if !Self.better(old, candidate), let new = candidate.choice,
                            old.choice.map({ new.path < $0.path }) ?? true { entries[identity] = candidate }
                } else { entries[identity] = candidate }
            }
        }
        var winner: Chosen? {
            guard !incomplete else { return nil }
            var best: Entry?, tied = false
            for entry in entries.values {
                if let top = best {
                    if Self.better(entry, top) { best = entry; tied = false }
                    else if !Self.better(top, entry) { tied = true }
                } else { best = entry }
            }
            return tied ? nil : best?.choice
        }
    }
}
