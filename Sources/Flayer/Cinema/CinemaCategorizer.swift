import Foundation

/// Local facts only. No network requests, URL resolution, file probes, or preferences reads.
enum CinemaCategorizer {
    /// Evidence is compared across *all* copies. A local filename is not stronger than a
    /// provider match on a less convenient copy.
    struct Evidence {
        let category: CinemaMediaCategory
        let rank: Int
    }

    static func category(for entry: CinemaEntry, override: CinemaMediaCategory? = nil) -> CinemaMediaCategory {
        override ?? evidence(for: entry).category
    }

    static func evidence(for entry: CinemaEntry) -> Evidence {
        let genres = Set(entry.genres.map(genreKey))
        if genres.contains("16") { return Evidence(category: .anime, rank: 6) }
        if genres.contains("99") { return Evidence(category: .documentary, rank: 6) }
        if let category = entry.category, category != .other, category != .creatorVideo {
            return Evidence(category: category, rank: 5)
        }
        if let type = entry.vod?.typeName, let category = vodCategory(type) {
            return Evidence(category: category, rank: 4)
        }
        if entry.creator != nil || entry.category == .creatorVideo { return Evidence(category: .creatorVideo, rank: 3) }

        // Scanners already apply MediaTitleParser and NFOReader. Only parse a leaf
        // again when a hand-supplied entry has no structural hints at all.
        if let film = entry.isFilm { return Evidence(category: film ? .movie : .series, rank: 2) }
        if entry.season != nil || entry.episode != nil { return Evidence(category: .series, rank: 2) }
        let parsed = MediaTitleParser.parse(path: entry.relativePath)
        if parsed.kindGuess == .anime { return Evidence(category: .anime, rank: 2) }
        if parsed.kindGuess == .series { return Evidence(category: .series, rank: 2) }
        if parsed.kind == .movie || parsed.isSeriesMovie { return Evidence(category: .movie, rank: 2) }
        if let folder = entry.relativePath.split(separator: "/").dropLast().last,
           SeriesFilmRules.isFilmsFolderName(String(folder)) {
            return Evidence(category: .movie, rank: 1)
        }
        return Evidence(category: .other, rank: 0)
    }

    private static func vodCategory(_ raw: String) -> CinemaMediaCategory? {
        let type = SeriesFilmRules.foldForComparison(raw)
        let animation = ["动漫", "动画", "番剧", "anime", "animation"] // l10n-ignore: provider vocabulary
        let documentary = ["纪录", "纪实", "记录片", "documentary", "documentaries"] // l10n-ignore: provider vocabulary
        let series = ["连续剧", "电视剧", "剧集", "短剧", "series", "tv show"] // l10n-ignore: provider vocabulary
        let movie = ["电影", "影片", "movie", "film"] // l10n-ignore: provider vocabulary
        if animation.contains(where: { type.contains($0) }) { return .anime }
        if documentary.contains(where: { type.contains($0) }) { return .documentary }
        if series.contains(where: { type.contains($0) }) { return .series }
        if movie.contains(where: { type.contains($0) }) || type.hasSuffix("片") { return .movie } // l10n-ignore: provider suffix
        if type.hasSuffix("剧") { return .series } // l10n-ignore: provider suffix
        return nil
    }

    /// Never translate identifiers used for filtering or shelf IDs. Coalesce the two
    /// category-defining TMDB genres with their common NFO names.
    static func genreKey(_ genre: CinemaGenre) -> String {
        var key = SeriesFilmRules.foldForComparison(genre.rawValue)
        if key.hasPrefix("tmdb:") { key.removeFirst(5) }
        switch key {
        case "动画", "动漫", "动画片", "animation", "anime": return "16" // l10n-ignore: incoming NFO values
        case "纪录片", "记录片", "纪录", "documentary", "documentaries": return "99" // l10n-ignore: incoming NFO values
        default: return key
        }
    }

    static func genreName(_ genre: CinemaGenre) -> String {
        switch genreKey(genre) {
        case "12": return FL("冒险")
        case "14": return FL("奇幻")
        case "16": return FL("动漫")
        case "18": return FL("剧情")
        case "27": return FL("恐怖")
        case "28": return FL("动作")
        case "35": return FL("喜剧")
        case "36": return FL("历史")
        case "37": return FL("西部")
        case "53": return FL("惊悚")
        case "80": return FL("犯罪")
        case "99": return FL("纪录片")
        case "878": return FL("科幻")
        case "9648": return FL("悬疑")
        case "10402": return FL("音乐")
        case "10749": return FL("爱情")
        case "10751": return FL("家庭")
        case "10752": return FL("战争")
        case "10759": return FL("动作与冒险")
        case "10762": return FL("儿童")
        case "10763": return FL("新闻")
        case "10764": return FL("真人秀")
        case "10765": return FL("科幻与奇幻")
        case "10766": return FL("肥皂剧")
        case "10767": return FL("脱口秀")
        case "10768": return FL("战争与政治")
        case "10770": return FL("电视电影")
        default: return genre.rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// Query terms can match different fields. Never index a URL, source path,
    /// watch position, provider credential, or raw snapshot payload.
    static func matches(_ title: CinemaTitle, terms: [String]) -> Bool {
        guard !terms.isEmpty else { return true }
        var fields = [title.title] + title.tags + title.genres.map(genreName)
        if let year = title.year { fields.append(String(year)) }
        for entry in title.entries {
            fields.append(entry.title)
            if let year = entry.year { fields.append(String(year)) }
            fields.append(contentsOf: entry.collectionNames)
            if let vod = entry.vod {
                fields.append(contentsOf: [vod.typeName, vod.actors, vod.director, vod.area].compactMap { $0 })
            }
            if let feed = entry.creator?.feedName { fields.append(feed) }
        }
        let haystack = SeriesFilmRules.foldForComparison(Set(fields).joined(separator: "\n"))
        return terms.allSatisfy { haystack.contains($0) }
    }

    static func searchTerms(_ query: String) -> [String] {
        SeriesFilmRules.foldForComparison(query).split(whereSeparator: \.isWhitespace).map(String.init)
    }

    /// Read the selected copy's facts, not the best claims from several copies.
    /// A contradictory release label cannot upgrade the actual resolution or HDR mode.
    static func badges(for entry: CinemaEntry) -> [String] {
        guard entry.creator == nil, entry.vod == nil else { return [] }
        let leaf = (entry.relativePath as NSString).lastPathComponent
        let name = (leaf as NSString).deletingPathExtension.uppercased()
        func labels(_ text: String) -> Set<String> {
            Set(text.split { !$0.isLetter && !$0.isNumber && $0 != "+" }.map(String.init))
        }
        let tokens = labels(name).subtracting(labels(entry.title.uppercased()))
        var result: [String] = []
        if let height = entry.videoHeight, height > 0 {
            result.append("\(height)p")
        } else {
            let labels = ["4320P": "4320p", "8K": "4320p", "2160P": "2160p", "4K": "2160p",
                          "1080P": "1080p", "720P": "720p", "480P": "480p"]
            let resolutions = Set(tokens.compactMap { labels[$0] })
            if resolutions.count == 1, let value = resolutions.first { result.append(value) }
        }
        if entry.hasHDR != false {
            if !tokens.contains("SDR"), let hdr = ["HDR10+", "HDR10", "HDR"].first(where: tokens.contains) {
                result.append(hdr)
            } else if entry.hasHDR == true { result.append("HDR") }
        }
        let audio = ["TRUEHD": "TrueHD", "DTS": "DTS", "DTSHDMA": "DTS-HD MA", "EAC3": "EAC3",
                     "AC3": "AC3", "FLAC": "FLAC", "AAC": "AAC", "OPUS": "Opus", "ATMOS": "Atmos"]
        if let raw = entry.audioCodec?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            let key = raw.uppercased().filter { $0.isLetter || $0.isNumber }
            if let label = audio[key] { result.append(label) }
        } else {
            let codecs = Set(tokens.compactMap { audio[$0] })
            if codecs.count == 1, let label = codecs.first { result.append(label) }
        }
        return result
    }
}
