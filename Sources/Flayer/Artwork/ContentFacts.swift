import Foundation

/// Which of the two TMDB search endpoints a match came from. The two endpoints use two genre id lists.
public enum TMDBMediaType: String, Codable, Sendable {
    case movie
    case tv
}

/// What the TMDB search answer that was already received for the poster match says about the title: the movie or tv flag
/// and the `genre_ids` list of the chosen row. Nothing here is requested separately.
public struct PosterContentFacts: Equatable, Codable, Sendable {
    public var media: TMDBMediaType
    public var genreIDs: [Int]

    public init(media: TMDBMediaType, genreIDs: [Int]) {
        self.media = media
        self.genreIDs = genreIDs
    }

    /// `genre_ids` of a search row: integers only, in order, without repeats, at most 32 (a hostile or broken answer cannot grow the store).
    static func genreIDs(from value: Any?) -> [Int] {
        guard let list = value as? [Any] else { return [] }
        var seen = Set<Int>()
        var result: [Int] = []
        for item in list.prefix(64) {
            guard let id = ArtworkJSON.int(item), id >= 0, seen.insert(id).inserted else { continue }
            result.append(id)
            if result.count == 32 { break }
        }
        return result
    }

    /// The two database columns: `content_media` (`movie` / `tv`) and `content_genres` (`18,53,35`, empty text for a known empty list).
    var columnValues: (media: String, genres: String) { (media.rawValue, genreIDs.map(String.init).joined(separator: ",")) }

    static func fromColumns(media: String?, genres: String?) -> PosterContentFacts? {
        guard let media, let type = TMDBMediaType(rawValue: media) else { return nil }
        let ids = (genres ?? "").split(separator: ",").compactMap { Int($0) }
        return PosterContentFacts(media: type, genreIDs: ids)
    }
}

/// The fixed table genre id -> content kind, for both TMDB genre lists (`/genre/movie/list` and `/genre/tv/list`), and the
/// name table for media-server genres. Pure; the lists are written down from the service's published genre lists (see the
/// report: they were not fetched by this code).
public enum AudioContentKindTable {
    /// TMDB movie genre ids that decide a kind of their own. The other movie genres (28 action, 12 adventure, 35 comedy,
    /// 80 crime, 18 drama, 10751 family, 14 fantasy, 36 history, 27 horror, 9648 mystery, 10749 romance, 878 science fiction,
    /// 53 thriller, 10752 war, 37 western) say nothing about sound handling and leave the kind to the film flag.
    public static let movie: [Int: AudioContentKind] = [16: .animation, 99: .documentary, 10402: .music, 10770: .film]
    /// TMDB tv genre ids that decide a kind of their own (the other tv ids: 10759, 35, 80, 18, 10751, 10762 kids, 9648, 10763 news,
    /// 10764 reality, 10765, 10766 soap, 10767 talk, 10768, 37).
    public static let tv: [Int: AudioContentKind] = [16: .animation, 99: .documentary]

    /// Animation wins over everything, documentary over music and the plain kinds, music over the plain kinds. With no special
    /// genre the kind is the one the flag gives (`movie` film, `tv` series); with neither a flag nor a special genre it is `unknown`.
    /// With a `media` flag only that flag's list is read; without one, both lists are (they never disagree on an id).
    public static func kind(genreIDs: [Int], media: TMDBMediaType?) -> AudioContentKind {
        var found: Set<AudioContentKind> = []
        for id in genreIDs {
            switch media {
            case .movie?: if let kind = movie[id] { found.insert(kind) }
            case .tv?: if let kind = tv[id] { found.insert(kind) }
            case nil: if let kind = movie[id] ?? tv[id] { found.insert(kind) }
            }
        }
        for special in [AudioContentKind.animation, .documentary, .music] where found.contains(special) { return special }
        switch media {
        case .movie?: return .film
        case .tv?: return .series
        case nil: return found.contains(.film) ? .film : .unknown
        }
    }

    public static func kind(of facts: PosterContentFacts) -> AudioContentKind { kind(genreIDs: facts.genreIDs, media: facts.media) }

    /// Media-server genre names (Jellyfin / Emby style), matched case-insensitively by substring like the picture side does for
    /// animation. Same precedence; nothing matched is `unknown` (the server's genres do not say film or series).
    public static func kind(genreNames: [String]) -> AudioContentKind {
        let lowered = genreNames.map { $0.lowercased() }
        func has(_ needles: [String]) -> Bool { lowered.contains { name in needles.contains { name.contains($0) } } }
        if has(["anime", "animation", "动画", "动漫", "アニメ"]) { return .animation }  // l10n-ignore: words matched against server genre names, never shown
        if has(["documentary", "纪录", "紀錄", "ドキュメンタリー"]) { return .documentary }  // l10n-ignore: words matched against server genre names, never shown
        if has(["music", "音乐", "音樂", "musical", "concert", "演唱会", "音楽"]) { return .music }  // l10n-ignore: words matched against server genre names, never shown
        return .unknown
    }
}
