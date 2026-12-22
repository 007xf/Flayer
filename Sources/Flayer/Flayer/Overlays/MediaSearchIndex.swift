import Foundation

/// Owned by one search overlay. Only names/metadata feed the expensive Unicode transforms.
@MainActor
final class MediaSearchIndex {
    struct Ranking: Equatable {
        var cinema: [Int]
        var home: [Int]
    }

    private struct TextInput: Equatable {
        let title: String
        let extras: [String]
    }

    private struct Entry {
        let offset: Int
        let date: Date
        let input: TextInput
        let keys: MediaSearchRules.Keys
    }

    private var lastCinema: [CinemaTitle] = []
    private var lastHome: [HomeTitle] = []
    private var language: FlayerL10n.Language?
    private var cinemaEntries: [String: Entry] = [:]
    private var homeEntries: [String: Entry] = [:]
    private var lastQuery: String?
    private var ranking = Ranking(cinema: [], home: [])

    private(set) var buildCount = 0
    private(set) var keyBuildCount = 0
    private(set) var scoringPassCount = 0

    func results(for query: String, cinema: [CinemaTitle], home: [HomeTitle], language: FlayerL10n.Language) -> Ranking {
        let relocalize = self.language != language
        // Unchanged value snapshots share their array storage. Selection and online results are deliberately not inputs.
        let cinemaChanged = relocalize || lastCinema != cinema
        let homeChanged = relocalize || lastHome != home
        if cinemaChanged || homeChanged {
            if cinemaChanged {
                cinemaEntries = index(cinema, previous: relocalize ? [:] : cinemaEntries) { title in
                    var extras = title.genres.map(\.rawValue) + title.tags + title.badges
                    if let year = title.year { extras.append(String(year)) }
                    extras.append(MediaSearchRules.cinemaCategoryLabel(title.customCategory ?? title.category))
                    return (title.id, title.lastPlayedAt ?? title.addedAt, TextInput(title: title.title, extras: extras))
                }
                lastCinema = cinema
            }
            if homeChanged {
                homeEntries = index(home, previous: relocalize ? [:] : homeEntries) { title in
                    var extras = [title.captionText]
                    if let year = title.year { extras.append(String(year)) }
                    if let name = title.collectionName { extras.append(name) }
                    extras.append(contentsOf: title.memberFilms.map(\.title.displayTitle))
                    return (title.key, title.lastPlayed, TextInput(title: title.displayTitle, extras: extras))
                }
                lastHome = home
            }
            self.language = language
            buildCount += 1
            lastQuery = nil
        }
        if lastQuery == query { return ranking }
        let terms = MediaSearchRules.terms(for: query)
        ranking = Ranking(cinema: rank(cinemaEntries, terms: terms), home: rank(homeEntries, terms: terms))
        lastQuery = query
        scoringPassCount += 1
        return ranking
    }

    private func index<T>(_ values: [T], previous: [String: Entry],
                          describe: (T) -> (String, Date, TextInput)) -> [String: Entry] {
        var next: [String: Entry] = [:]
        next.reserveCapacity(values.count)
        for (offset, value) in values.enumerated() {
            let (id, date, input) = describe(value)
            guard next[id] == nil else { continue }
            let keys: MediaSearchRules.Keys
            if let old = previous[id], old.input == input { keys = old.keys }
            else {
                keys = MediaSearchRules.Keys(title: input.title, extras: input.extras)
                keyBuildCount += 1
            }
            next[id] = Entry(offset: offset, date: date, input: input, keys: keys)
        }
        return next
    }

    private func rank(_ entries: [String: Entry], terms: [MediaSearchRules.Term]) -> [Int] {
        let scored: [(offset: Int, date: Date, score: Int)] = entries.values.compactMap { entry in
            guard let score = MediaSearchRules.score(terms: terms, keys: entry.keys) else { return nil }
            return (entry.offset, entry.date, score)
        }
        return scored.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            if $0.date != $1.date { return $0.date > $1.date }
            return $0.offset < $1.offset
        }.prefix(MediaSearchRules.maxPerSection).map { $0.offset }
    }
}
