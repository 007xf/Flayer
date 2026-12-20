import CryptoKit
import Foundation

/// Endpoint addresses remain confined to the existing catalog/probe; discovery never persists any of them.
struct VodFollowCandidate: Sendable {
    var selection: VodLineSelection
    var episodes: Set<Int>
    var aligned: Set<Int>
    var height: Int?
    var usable = true
}
struct VodFollowListing: Sendable {
    var lines: [VodFollowCandidate] = []
    var year: Int?
    var card: String?
}

enum VodFollowCatalog {
    static func routeKey(_ line: VodLineSelection) -> String? {
        guard line.vodID.utf8.count <= 512, line.lineName.utf8.count <= 100 else { return nil }
        var hash = SHA256()
        for text in [line.sourceID.uuidString, line.vodID, String(line.lineIndex), line.lineName] {
            let bytes = Data(text.utf8)
            var size = UInt64(bytes.count).bigEndian
            withUnsafeBytes(of: &size) { hash.update(bufferPointer: $0) }
            hash.update(data: bytes)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
    static func matches(_ t: VodTitle, _ r: VodFollowRecord) -> Bool {
        matches(t, r, allowingMissingYear: false)
    }

    /// An undated search hit is not proof of a dated follow, even if the list already supplied a playlist.
    static func candidate(_ title: VodTitle, for record: VodFollowRecord) -> VodTitle? {
        guard matches(title, record, allowingMissingYear: true) else { return nil }
        guard title.year == nil, (record.year ?? record.resolvedYear) != nil else { return title }
        var pending = title
        for i in pending.offers.indices {
            pending.offers[i].detailLoaded = false
            pending.offers[i].lines = []
        }
        return pending
    }

    private static func matches(_ t: VodTitle, _ r: VodFollowRecord, allowingMissingYear: Bool) -> Bool {
        let n = VodNormalizedTitle.parse(t.title)
        let expected = VodNormalizedTitle.parse(r.title)
        let expectedYear = r.year ?? r.resolvedYear
        // Identity normalization already folds writing systems. The opt-in controls alternate outgoing query text, not identity.
        let sameName = n.normalizedTitle == expected.normalizedTitle || (r.resolvedCard != nil && t.titleKey == r.resolvedCard)
        return sameName && (t.season ?? n.season) == r.season
            && (expectedYear == nil || t.year == expectedYear || (allowingMissingYear && t.year == nil))
            && (expectedYear != nil || r.resolvedCard == nil || t.titleKey == r.resolvedCard)
    }

    // CMS `number` is a list POSITION. Do not turn sparse, reversed, special or trailer labels into guessed episodes.
    private static let episodePattern = try! NSRegularExpression(
        pattern: #"^(?:第\s*([0-9]{1,4})\s*[集话話回期]|(?:ep(?:isode)?|e)\s*0*([0-9]{1,4})|([0-9]{1,4})|s([0-9]{1,2})e([0-9]{1,4}))$"#,  // l10n-ignore: Match incoming episode labels, independent of interface language.
        options: [.caseInsensitive])
    static func logical(_ episode: VodEpisode, season: Int?) -> Int? {
        episode.hasSourceLabel ? logical(label: episode.label, season: season) : nil
    }
    /// Only these generated templates in our historical language catalogs can also pass the explicit-number parser.
    /// Checking without loading all localization tables preserves fast history-only opens after a language change.
    static func isLegacyDisplayOrdinal(_ label: String, number: Int) -> Bool {
        label == FL("第 \(number) 集") || label == "第 \(number) 集" || label == "第\(number)話"  // l10n-ignore: The literal alternatives identify previously stored display ordinals.
            || label.caseInsensitiveCompare("Episode \(number)") == .orderedSame
    }
    static func logical(label raw: String, season: Int?) -> Int? {
        let label = raw.precomposedStringWithCompatibilityMapping.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let match = episodePattern.firstMatch(in: label, range: NSRange(label.startIndex..., in: label)) else { return nil }
        func num(_ i: Int) -> Int? { Range(match.range(at: i), in: label).flatMap { Int(label[$0]) } }
        if let s = num(4), s != (season ?? 1) { return nil }
        return (num(1) ?? num(2) ?? num(3) ?? num(5)).flatMap { (1...VodFollowState.maximumEpisodes).contains($0) ? $0 : nil }
    }

    /// Only source-provided labels are evidence. A playlist position is not an episode number.
    static func uniqueEpisode(_ number: Int, in line: VodPlayLine, season: Int?) -> VodEpisode? {
        var match: VodEpisode?
        for entry in line.episodes where logical(entry, season: season) == number {
            guard match == nil, entry.number > 0 else { return nil }
            match = entry
        }
        guard let match, line.episodes.filter({ $0.number == match.number }).count == 1 else { return nil }
        return match
    }

    static func isSingleFilmEntry(_ line: VodPlayLine) -> Bool {
        guard line.episodes.count == 1, let entry = line.episodes.first, entry.hasSourceLabel else { return false }
        return ["正片", "电影", "電影", "movie", "full movie", "hd", "hd中字"].contains(entry.label.lowercased())  // l10n-ignore: CMS film aliases, not display text.
    }

    /// New bare entries persist an empty label. Only an old placeholder over a still-bare
    /// live slot is ambiguous; "Episode 2" supplied by the source is a genuine number.
    static func recordedNumber(_ record: VodItemRecord, season: Int?, in line: VodPlayLine? = nil) -> Int? {
        guard record.episode > 0, !record.episodeLabel.isEmpty else { return nil }
        if line?.episodes.first(where: { $0.number == record.episode })?.hasSourceLabel == false,
           isLegacyDisplayOrdinal(record.episodeLabel, number: record.episode) { return nil }
        return logical(label: record.episodeLabel, season: season)
    }

    /// A duplicate label is safe to reopen only while the recorded slot still agrees.
    /// New follow / next targets have no such slot and continue to require a unique label.
    static func recordedEpisode(_ number: Int, position: Int, in line: VodPlayLine, season: Int?) -> VodEpisode? {
        if let unique = uniqueEpisode(number, in: line, season: season) { return unique }
        let matches = line.episodes.filter { $0.number == position }
        guard matches.count == 1, let entry = matches.first, logical(entry, season: season) == number else { return nil }
        return entry
    }

    /// Prefer exact spelling. A missing name may have a positional fallback, an ambiguous one never does.
    static func uniqueLine(in lines: [VodPlayLine], named name: String, ifMissing fallback: VodPlayLine? = nil) -> VodPlayLine? {
        let exact = lines.filter { $0.name == name }
        let matches = exact.isEmpty ? lines.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame } : exact
        if matches.isEmpty { return fallback }
        return matches.count == 1 ? matches.first : nil
    }

    static func uniqueLine(in title: VodTitle, sourceID: UUID, vodID: String, named name: String) -> VodPlayLine? {
        let lines = title.offers.filter { $0.source.id == sourceID && $0.vodID == vodID }.flatMap(\.lines)
        return uniqueLine(in: lines, named: name)
    }

    /// After a previous switch the stable position can differ from the entry on the playing line.
    static func currentEpisode(in title: VodTitle, line selection: VodLineSelection?, position: Int,
                               record: VodItemRecord?) -> VodEpisode? {
        guard position > 0 else { return nil }
        let line: VodPlayLine?
        if let record, record.titleKey == title.titleKey {
            line = uniqueLine(in: title, sourceID: record.sourceID, vodID: record.vodID, named: record.line)
        } else if let selection {
            line = uniqueLine(in: title, sourceID: selection.sourceID, vodID: selection.vodID, named: selection.lineName)
        } else { return nil }
        guard let line else { return nil }
        let season = title.season ?? VodNormalizedTitle.parse(title.title).season
        if let record, record.titleKey == title.titleKey, let number = recordedNumber(record, season: season, in: line) {
            return recordedEpisode(number, position: position, in: line, season: season)
        }
        return line.episodes.first { $0.number == position }
    }

    static func switchedEpisode(in line: VodPlayLine, current: VodEpisode?, position: Int, season: Int?) -> VodEpisode? {
        if let current, let number = logical(current, season: season) {
            return uniqueEpisode(number, in: line, season: season)
        }
        if position <= 0 { return line.episodes.first }
        return line.episodes.first { $0.number == position }
    }

    /// Neither foreground playback nor a background check may guess between two possible cards.
    static func needsAnotherPage(
        _ candidates: [VodTitle], for record: VodFollowRecord, page: Int, hasMore: Bool,
        failed: Bool, options: VodSupplyOptions
    ) throws -> Bool {
        guard candidates.count <= 1 else { throw VodFollowError.ambiguous }
        if hasMore, page < min(3, max(1, options.maxPages)) { return true }
        let dated = record.year != nil || record.resolvedYear != nil
        if hasMore || failed {
            if candidates.isEmpty { throw hasMore && !dated ? VodFollowError.ambiguous : VodFollowError.unavailable }
            if !dated || candidates.first?.year == nil { throw VodFollowError.ambiguous }
        }
        return false
    }

    static func lookup(
        _ r: VodFollowRecord, sources: [VodSource], catalog: VodCatalog, probe: VodProbe, quality: Bool,
        options: VodSupplyOptions = .init(),
        onPage: @escaping @MainActor @Sendable (VodSearchResult, [VodSource]) -> Void = { _, _ in },
        allowed: @escaping @MainActor @Sendable () -> Bool
    ) async throws -> VodFollowListing {
        guard !sources.isEmpty else { throw VodFollowError.noSources }
        var titles: [VodTitle] = []
        var failed = false
        var page = 1
        while true {
            try Task.checkCancellation()
            guard await allowed() else { throw VodFollowError.stale }
            let result = await catalog.search(query: r.title, sources: sources, page: page, options: options)
            let accepted = await MainActor.run {
                guard !Task.isCancelled, allowed() else { return false }
                onPage(result, sources)
                return true
            }
            guard accepted else { throw VodFollowError.stale }
            failed = failed || !result.failures.isEmpty
            let hits = result.titles.compactMap { candidate($0, for: r) }
            titles = VodCatalog.merge(existing: titles, offers: hits.flatMap(\.offers), sourceOrder: sources.map(\.id))
            guard try needsAnotherPage(titles, for: r, page: page, hasMore: result.hasMore, failed: failed,
                                       options: options) else { break }
            page += 1
        }
        guard let title = titles.first else { return .init() }
        try Task.checkCancellation()
        guard await allowed() else { throw VodFollowError.stale }
        let detail = await catalog.loadDetail(for: title, hideAdult: options.hideAdult)
        guard matches(detail.title, r) else { throw VodFollowError.ambiguous }
        var lines: [VodFollowCandidate] = []
        var subset = detail.title
        subset.titleKey += ":follow:\(r.suggestedEpisode)"
        subset.offers = []
        var probeBudget = 8
        for offer in detail.title.offers.prefix(64) {
            var reduced = offer
            reduced.lines = []
            for line in offer.lines.prefix(64) {
                guard lines.count < 256 else { break }
                let selection = VodLineSelection(
                    sourceID: offer.source.id, vodID: offer.vodID, lineName: line.name, lineIndex: line.index)
                var episodes: Set<Int> = []
                var aligned: Set<Int> = []
                var repeated: Set<Int> = []
                for e in line.episodes.prefix(VodFollowState.maximumEpisodes) {
                    if let n = logical(e, season: r.season) {
                        if !episodes.insert(n).inserted { repeated.insert(n) }
                        if n == e.number { aligned.insert(n) }
                    }
                }
                // A single directly playable movie is a first availability, never a guessed numbered series.
                if detail.title.isFilm && episodes.isEmpty && isSingleFilmEntry(line) { episodes = [1] }
                aligned.subtract(repeated)
                lines.append(.init(selection: selection, episodes: episodes, aligned: aligned))
                if quality, probeBudget > 0, aligned.contains(r.suggestedEpisode),
                    let e = line.episodes.first(where: { $0.number == r.suggestedEpisode })
                {
                    var only = line
                    only.episodes = [e]
                    reduced.lines.append(only)
                    probeBudget -= 1
                }
            }
            if !reduced.lines.isEmpty { subset.offers.append(reduced) }
        }
        if !subset.offers.isEmpty {
            try Task.checkCancellation()
            guard await allowed() else { throw VodFollowError.stale }
            let probes = await probe.probe(title: subset)
            let byLine = Dictionary(probes.map { ($0.selection, $0) }, uniquingKeysWith: { first, _ in first })
            for i in lines.indices where byLine[lines[i].selection] != nil {
                let p = byLine[lines[i].selection]!
                lines[i].usable = p.playable
                lines[i].height = p.resolutionHeight.flatMap { (1...8640).contains($0) ? $0 : nil }
            }
        }
        if lines.allSatisfy({ $0.episodes.isEmpty }) && (failed || !detail.failures.isEmpty) { throw VodFollowError.unavailable }
        return .init(lines: lines, year: detail.title.year, card: VodFollowState.plain(detail.title.titleKey, max: 150))
    }
}
