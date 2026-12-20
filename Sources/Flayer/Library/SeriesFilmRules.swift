import Foundation

/// Pure, stateless rules for grouping franchise films into a series (folder rule, matched-title rule with guards,
/// and fallback display parsing for unmatched film filenames). Zero I/O and zero network.
public enum SeriesFilmRules {
    private static let traditionalToSimplified = StringTransform("Hant-Hans")

    // MARK: Folder rule (Decision 1)

    private static let filmsFolderYearRegex = try! NSRegularExpression(
        pattern: #"[\(（\[]\s*(?:19|20)\d{2}(?:\s*[-–—~]\s*(?:19|20)\d{2})?\s*[\)）\]]|(?:^|[\s._\-–—])(?:19|20)\d{2}(?:\s*[-–—~]\s*(?:19|20)\d{2})?(?=$|[\s._\-–—])"#  // l10n-ignore: folder pattern, never shown
    )

    private static let filmsFolderExactNames: Set<String> = [
        "剧场版", "剧场版合集", "剧场版全集", "电影", "电影版", "电影合集", "电影版合集", "电影全集",  // l10n-ignore: folder vocabulary, never shown
        "movie", "movies", "film", "films", "themovie", "themovies", "thefilm", "thefilms",
        "moviecollection", "moviescollection", "filmcollection", "filmscollection",
        "themoviecollection", "themoviescollection",
        "movie合集", "movies合集", "film合集", "films合集",  // l10n-ignore: folder vocabulary, never shown
        "剧场版collection", "电影collection", "电影版collection",  // l10n-ignore: folder vocabulary, never shown
    ]

    /// Generic OS / library container folder names that are never a single series' dedicated root directory.
    private static let genericContainerFolderNames: Set<String> = [
        "download", "downloads", "desktop", "document", "documents",
        "video", "videos", "movie", "movies", "film", "films",
        "tv", "tvshow", "tvshows", "show", "shows", "series", "drama", "dramas",
        "anime", "animation", "cartoon", "cartoons", "media", "library",
        "shared", "public", "temp", "tmp", "incoming", "completed", "complete",
        "torrent", "torrents", "bt", "pt", "nas", "dav", "webdav",
        "home", "user", "users", "volume", "volumes", "root",
        "newfolder", "untitledfolder", "inbox", "unsorted", "misc", "other", "others", "collection", "collections",
        "clip", "clips", "recording", "recordings", "screenshot", "screenshots",
        "下载", "桌面", "文稿", "文档", "视频", "影片", "电影", "剧集", "电视剧", "连续剧",  // l10n-ignore: folder vocabulary, never shown
        "美剧", "日剧", "韩剧", "英剧", "国产剧", "港剧", "台剧",  // l10n-ignore: folder vocabulary, never shown
        "动漫", "动画", "番剧", "追番", "新番", "完结番",  // l10n-ignore: folder vocabulary, never shown
        "媒体", "媒体库", "影音", "共享", "临时", "新建文件夹", "未命名文件夹", "其他", "未分类", "合集",  // l10n-ignore: folder vocabulary, never shown
    ]

    /// Non-series ancillary subfolders commonly found inside a single series root alongside `S01/` and `剧场版合集/`.
    private static let ancillarySeriesSubfolderNames: Set<String> = [
        "sub", "subs", "subtitle", "subtitles", "font", "fonts",
        "extra", "extras", "bonus", "bonuses", "featurette", "featurettes",
        "specialfeature", "specialfeatures", "behindthescenes", "deletedscenes",
        "interview", "interviews", "trailer", "trailers", "pv", "cm",
        "ncop", "nced", "op", "ed", "oped", "ost", "cd", "cds", "music", "soundtrack",
        "scan", "scans", "booklet", "artwork", "art", "cover", "covers", "menu", "menus",
        "bdmv", "certificate", "sp", "sps", "ova", "ovas", "oad", "oads",
        "字幕", "外挂字幕", "字体", "特效字幕", "花絮", "特典", "特典映像", "映像特典",  // l10n-ignore: folder vocabulary, never shown
        "原声", "音乐", "扫图", "封面", "宣传", "预告", "预告片", "剧照", "设定集", "菜单",  // l10n-ignore: folder vocabulary, never shown
    ]

    private static func compactFoldedName(_ rawName: String) -> String {
        let work = foldForComparison(rawName.trimmingCharacters(in: .whitespacesAndNewlines))
        var compact = ""
        for ch in work where ch.isLetter || ch.isNumber {
            compact.append(ch)
        }
        return compact
    }

    /// True when `rawName` is a generic OS or media-library container folder (such as `Downloads`, `TV`, `动漫`, `媒体库`),
    /// a films folder, or a bare season folder — never a dedicated single-series root directory.
    public static func isGenericContainerFolderName(_ rawName: String) -> Bool {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "/" else { return true }
        if isFilmsFolderName(trimmed) || MediaTitleParser.seasonNumber(ofFolderName: trimmed) != nil {
            return true
        }
        return isStopContainerFolderName(trimmed)
    }

    /// True when `rawName` is a stop container folder during upward path walking (`Downloads`, `Desktop`, `Documents`,
    /// `Users`, `Volumes`, `TV`, `动漫`, `下载`, `Clips`, `dav`, etc.). Excludes transparent season/films folders.
    public static func isStopContainerFolderName(_ rawName: String) -> Bool {
        let trimmed = rawName.precomposedStringWithCompatibilityMapping
            .replacingOccurrences(of: "\u{3000}", with: " ")  // l10n-ignore: ideographic space normalization, never shown
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "/" else { return true }
        let compact = compactFoldedName(trimmed)
        guard !compact.isEmpty else { return true }
        return genericContainerFolderNames.contains(compact)
    }

    /// True when `rawName` is a common ancillary subfolder inside a single series root (subtitles, fonts, extras, OST, etc.).
    public static func isAncillarySeriesSubfolderName(_ rawName: String) -> Bool {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let compact = compactFoldedName(trimmed)
        guard !compact.isEmpty else { return false }
        return ancillarySeriesSubfolderNames.contains(compact)
    }

    /// True when a folder name denotes a series' films subfolder (`剧场版`, `剧场版合集`, `劇場版`, `电影`, `电影版`,
    /// `Movie`, `Movies`, `Film`, `Films`, `The Movie`, case-insensitive, optional year, optional `合集` / `collection`).
    public static func isFilmsFolderName(_ rawName: String) -> Bool {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "/" else { return false }
        var work = foldForComparison(trimmed)
        let range = NSRange(work.startIndex..., in: work)
        work = filmsFolderYearRegex.stringByReplacingMatches(in: work, range: range, withTemplate: " ")
        var compact = ""
        for ch in work where ch.isLetter || ch.isNumber {
            compact.append(ch)
        }
        guard !compact.isEmpty else { return false }
        return filmsFolderExactNames.contains(compact)
    }

    /// Canonical directory key for comparing folder containment across local files and remote drives.
    public static func directoryKey(for url: URL) -> String {
        if url.isFileURL {
            var path = url.standardizedFileURL.path
            while path.count > 1, path.hasSuffix("/") { path.removeLast() }
            return "file:" + path
        }
        let scheme = (url.scheme ?? "").lowercased()
        let host = (url.host ?? "").lowercased()
        let port = url.port.map { ":\($0)" } ?? ""
        var path = url.path
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return "remote:\(scheme)://\(host)\(port)\(path)"
    }

    /// Immediate parent directory of a file or directory URL, or nil at root.
    public static func parentDirectory(of url: URL) -> URL? {
        if url.isFileURL {
            let std = url.standardizedFileURL
            let parent = std.deletingLastPathComponent().standardizedFileURL
            return parent.path == std.path ? nil : parent
        }
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        components.query = nil
        components.fragment = nil
        var path = components.path
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        guard path.count > 1, let slash = path.lastIndex(of: "/") else { return nil }
        let parentPath = slash == path.startIndex ? "/" : String(path[..<slash])
        components.path = parentPath
        return components.url
    }

    /// The dedicated series root directory implied by one episode/special file URL, if any:
    /// - The parent of a bare season folder (`S01`, `Season 2`, `Specials`, …) ONLY when that parent folder's own
    ///   parsed base key (year stripped, so `（2006）星环战记` matches `星环战记`) is in `seriesBaseKeys`, OR
    /// - The immediate parent folder when that folder's own parsed base key matches one of `seriesBaseKeys`.
    public static func seriesRootDirectory(forEpisodeURL url: URL, seriesBaseKeys: Set<String>) -> URL? {
        guard !seriesBaseKeys.isEmpty, let parent = parentDirectory(of: url) else { return nil }
        let parentName = parent.lastPathComponent
        guard !parentName.isEmpty, parentName != "/" else { return nil }
        if MediaTitleParser.seasonNumber(ofFolderName: parentName) != nil {
            guard let root = parentDirectory(of: parent) else { return nil }
            let rootName = root.lastPathComponent
            guard !rootName.isEmpty, rootName != "/" else { return nil }
            let parsedRoot = MediaTitleParser.parse(name: rootName, isFolder: true)
            let rootBase = baseKey(of: parsedRoot.titleKey)
            guard !rootBase.isEmpty, seriesBaseKeys.contains(rootBase) else { return nil }
            return root
        }
        let parsedParent = MediaTitleParser.parse(name: parentName, isFolder: true)
        let parentBase = baseKey(of: parsedParent.titleKey)
        if !parentBase.isEmpty, seriesBaseKeys.contains(parentBase) {
            return parent
        }
        return nil
    }

    /// Candidate series root directory implied by an episode/special file sitting inside a bare season folder
    /// (`S01`, `Season 1`, `Specials`, …) when its parent folder is not a generic OS/library container folder
    /// (such as `Downloads`, `TV`, or `动漫`). Supports different-script layouts like
    /// `动漫/（2006）星环战记/S01/[Group] Hoshi no Wa - 01.mkv`, provided callers verify that no other series
    /// shares that root.
    public static func candidateSeasonParentRoot(forEpisodeURL url: URL) -> URL? {
        guard let parent = parentDirectory(of: url) else { return nil }
        let parentName = parent.lastPathComponent
        guard !parentName.isEmpty, parentName != "/",
              MediaTitleParser.seasonNumber(ofFolderName: parentName) != nil,
              let root = parentDirectory(of: parent) else {
            return nil
        }
        let rootName = root.lastPathComponent
        guard !rootName.isEmpty, rootName != "/",
              !isGenericContainerFolderName(rootName) else {
            return nil
        }
        return root
    }

    /// True when `fileURL` sits directly inside a films folder (`剧场版合集/`, `Movies/`, …) that itself sits
    /// directly inside one of `seriesRootKeys`. Deeper subfolders of the films folder return false.
    public static func isFileDirectlyInFilmsFolder(fileURL: URL, seriesRootKeys: Set<String>) -> Bool {
        guard !seriesRootKeys.isEmpty,
              let filmsFolder = parentDirectory(of: fileURL),
              isFilmsFolderName(filmsFolder.lastPathComponent),
              let seriesRoot = parentDirectory(of: filmsFolder) else {
            return false
        }
        return seriesRootKeys.contains(directoryKey(for: seriesRoot))
    }

    /// Extended Rule A (D2.5): true when `fileURL` sits directly inside a named subfolder (not a season, specials,
    /// ancillary, generic, weak-unit, or year-tagged standalone folder) that sits directly inside one of `seriesRootKeys`.
    public static func isFileDirectlyInNamedSubfolder(fileURL: URL, seriesRootKeys: Set<String>) -> Bool {
        guard !seriesRootKeys.isEmpty,
              let subfolder = parentDirectory(of: fileURL),
              let seriesRoot = parentDirectory(of: subfolder),
              seriesRootKeys.contains(directoryKey(for: seriesRoot)) else {
            return false
        }
        let name = MediaTitleParser.trimFolderName(subfolder.lastPathComponent)
        guard !name.isEmpty, name != "/",
              MediaTitleParser.seasonNumber(ofFolderName: name) == nil,
              !isFilmsFolderName(name),
              !isAncillarySeriesSubfolderName(name),
              !isStopContainerFolderName(name),
              MediaTitleParser.weakUnitFolderLabel(name) == nil,
              !MediaTitleParser.isQualityOrReleaseOnlyFolder(name) else {
            return false
        }
        // A subfolder carrying its own year is treated as a standalone dated film folder, not a unit of the enclosing folder.
        let parsedSub = MediaTitleParser.parse(name: name, isFolder: true)
        return !parsedSub.title.isEmpty && parsedSub.year == nil
    }

    /// True when `fileURL` sits directly inside a weak unit subfolder (`0`, `2`, `II`, …) directly inside one of
    /// `seriesRootKeys`. Used by Home's Rule A fold ONLY when the series page explicitly persisted `unit_role == "film"` (S3).
    public static func isFileDirectlyInWeakUnitSubfolder(fileURL: URL, seriesRootKeys: Set<String>) -> Bool {
        guard !seriesRootKeys.isEmpty,
              let subfolder = parentDirectory(of: fileURL),
              let seriesRoot = parentDirectory(of: subfolder),
              seriesRootKeys.contains(directoryKey(for: seriesRoot)) else {
            return false
        }
        let name = MediaTitleParser.trimFolderName(subfolder.lastPathComponent)
        return !name.isEmpty && MediaTitleParser.weakUnitFolderLabel(name) != nil
    }

    /// Base title key without any `|YYYY` or `#film` suffix.
    /// Unit scope suffixes (`#sN`) are preserved on the base key (`晴空物语|2009#s2` -> `晴空物语#s2`)
    /// so split units never collide with their anchor's base key.
    public static func baseKey(of key: String) -> String {
        var work = key
        if work.hasSuffix(HomeModelBuilder.filmKeySuffix) {
            work = String(work.dropLast(HomeModelBuilder.filmKeySuffix.count))
        }
        if let scope = SeriesUnitScope.parse(work) {
            let anchorBase = baseKey(of: scope.anchorKey)
            return anchorBase.isEmpty ? "" : SeriesUnitScope.unitKey(anchorKey: anchorBase, season: scope.season)
        }
        return String(work.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
    }

    // MARK: Matched-title rule (Decision 2, Guards 4-6)

    private static let leadingTheatricalRegex = try! NSRegularExpression(
        pattern: #"^(?:剧场版|电影版|映画|the\s+movie|movie)(?:\s*[:：\-–—·・/／]\s*|\s+|$)"#,  // l10n-ignore: title matching vocabulary, never shown
        options: [.caseInsensitive]
    )
    private static let trailingBoundaryTheatricalRegex = try! NSRegularExpression(
        pattern: #"^(?:剧场版|电影版|映画|the\s+movie|movie|part|chapter|第\s*(?:[0-9]{1,2}|[一二两三四五六七八九十]{1,3})\s*部)(?=$|[\s:：\-–—·・/／(（\[【「『0-9\p{Han}])"#,  // l10n-ignore: title matching vocabulary, never shown
        options: [.caseInsensitive]
    )
    private static let asciiRomanPrefixRegex = try! NSRegularExpression(
        pattern: #"^(?:xx|xix|xviii|xvii|xvi|xv|xiv|xiii|xii|xi|x|ix|viii|vii|vi|v|iv|iii|ii)(?=$|[^a-z])"#,
        options: [.caseInsensitive]
    )
    private static let boundaryPunctuation = Set(":：-–—·・/／(（[【「『~～,，")  // l10n-ignore: punctuation delimiters

    /// Evaluates Rule B (matched-title prefix + boundary) together with Guards 4, 5, 6, and 6b (D3.2).
    public static func matchesSeriesByTitle(
        filmTitle: String,
        filmYear: Int?,
        filmFacts: PosterContentFacts?,
        seriesTitles: [String],
        seriesYear: Int?,
        seriesFacts: PosterContentFacts?
    ) -> Bool {
        // Guard 6b (D3.2): a TV series match is never a film.
        if filmFacts?.media == .tv {
            return false
        }
        // Guard 5: year plausibility (when both years are known, film >= series - 1).
        if let fYear = filmYear, let sYear = seriesYear, fYear < sYear - 1 {
            return false
        }
        // Guard 6: animation / live-action consistency (when both carry TMDB content facts).
        if let fFacts = filmFacts, let sFacts = seriesFacts {
            let fAnime = fFacts.genreIDs.contains(16)
            let sAnime = sFacts.genreIDs.contains(16)
            if fAnime != sAnime { return false }
        }
        let cleanedFilm = ArtworkTitleMatcher.stripTrailingYear(filmTitle).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedFilm.isEmpty else { return false }
        let filmFolded = foldPreservingRomanBoundary(cleanedFilm)
        let (filmCore, strippedMarker) = stripLeadingTheatrical(filmFolded)
        guard !filmCore.isEmpty else { return false }

        for rawSeries in seriesTitles {
            let cleanedSeries = ArtworkTitleMatcher.stripTrailingYear(rawSeries).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanedSeries.isEmpty, meetsMinimumSeriesTitleLength(cleanedSeries) else { continue }
            let seriesFolded = foldPreservingRomanBoundary(cleanedSeries)
            guard !seriesFolded.isEmpty else { continue }
            if filmCore == seriesFolded {
                if strippedMarker { return true }
                continue
            }
            guard filmCore.hasPrefix(seriesFolded) else { continue }
            let tail = String(filmCore[filmCore.index(filmCore.startIndex, offsetBy: seriesFolded.count)...])
            if hasValidTitleBoundary(tail) {
                return true
            }
        }
        return false
    }

    /// Guard 4: normalized series title has at least 2 CJK characters or 4 Latin alphanumeric characters.
    public static func meetsMinimumSeriesTitleLength(_ title: String) -> Bool {
        let norm = ArtworkTitleMatcher.normalize(title)
        guard !norm.isEmpty else { return false }
        var cjk = 0
        var latin = 0
        for scalar in norm.unicodeScalars {
            if isCJK(scalar) { cjk += 1 }
            else if scalar.value < 0x0250, CharacterSet.alphanumerics.contains(scalar) { latin += 1 }
        }
        return cjk >= 2 || latin >= 4
    }

    private static func stripLeadingTheatrical(_ folded: String) -> (String, Bool) {
        let range = NSRange(folded.startIndex..., in: folded)
        guard let match = leadingTheatricalRegex.firstMatch(in: folded, range: range),
              let full = Range(match.range, in: folded) else {
            return (folded, false)
        }
        let rest = String(folded[full.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rest.isEmpty else { return (folded, false) }
        return (rest, true)
    }

    private static func hasValidTitleBoundary(_ tail: String) -> Bool {
        guard let first = tail.first else { return false }
        if first.isWhitespace || boundaryPunctuation.contains(first) { return true }
        let range = NSRange(tail.startIndex..., in: tail)
        if trailingBoundaryTheatricalRegex.firstMatch(in: tail, range: range) != nil { return true }
        if asciiRomanPrefixRegex.firstMatch(in: tail, range: range) != nil { return true }
        return false
    }

    /// Folds width/case/Traditional->Simplified/Latin accents while inserting a space before Unicode Roman numerals
    /// (`Ⅰ`–`Ⅹ`, U+2160...U+216F) before compatibility mapping converts them to ASCII `i`, `ii`, `iii`, `iv`, etc.
    static func foldPreservingRomanBoundary(_ text: String) -> String {
        var spaced = ""
        spaced.reserveCapacity(text.count + 4)
        for scalar in text.unicodeScalars {
            if (0x2160...0x216F).contains(scalar.value) {
                spaced.append(" ")
            }
            spaced.unicodeScalars.append(scalar)
        }
        return foldForComparison(spaced)
    }

    static func foldForComparison(_ text: String) -> String {
        var folded = text.precomposedStringWithCompatibilityMapping.lowercased()
        if folded.unicodeScalars.contains(where: isIdeograph) {
            folded = folded.applyingTransform(traditionalToSimplified, reverse: false) ?? folded
        }
        var kept = String.UnicodeScalarView()
        var lastWasLatin = false
        for scalar in folded.decomposedStringWithCanonicalMapping.unicodeScalars {
            if scalar.properties.generalCategory == .nonspacingMark, lastWasLatin { continue }
            kept.append(scalar)
            lastWasLatin = scalar.value < 0x0250
        }
        return String(kept).precomposedStringWithCanonicalMapping
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// True when `candidateTitle` contains `seriesTitle` after folding (used for TMDB movie search filtering, Decision 5).
    public static func foldedTitle(_ candidateTitle: String, containsSeriesTitle seriesTitle: String) -> Bool {
        let sNorm = ArtworkTitleMatcher.normalize(seriesTitle)
        let cNorm = ArtworkTitleMatcher.normalize(candidateTitle)
        guard !sNorm.isEmpty, !cNorm.isEmpty else { return false }
        return cNorm.contains(sNorm)
    }

    // MARK: Film bracket parsing & fallback name (Decisions 5 & 6)

    public struct ParsedFilmDescriptor: Equatable, Sendable {
        /// Parsed installment number (`Ⅰ` -> 1, `Ⅱ` -> 2, `Ⅲ` -> 3, `Ⅳ` -> 4, `01` -> 1, etc.).
        public var partNumber: Int?
        /// Roman numeral display label when a part number was found (`"Ⅰ"`, `"Ⅱ"`, `"Ⅲ"`, `"Ⅳ"`, ...).
        public var romanLabel: String?
        /// Extracted subtitle text (e.g. `"起源"`, `"叛途"`, `"复活的星环"`).
        public var subtitle: String?

        public init(partNumber: Int? = nil, romanLabel: String? = nil, subtitle: String? = nil) {
            self.partNumber = partNumber
            self.romanLabel = romanLabel ?? partNumber.flatMap(SeriesFilmRules.romanString(for:))
            self.subtitle = subtitle
        }

        /// True when neither a part number nor a subtitle could be extracted from the file name.
        public var isEmpty: Bool {
            partNumber == nil && (subtitle?.isEmpty ?? true)
        }

        /// Cleaned fallback title when unmatched (`"剧场版 Ⅰ · 起源"`, `"剧场版 · 复活的星环"`, never the raw stem).
        public func fallbackTitle(prefix: String) -> String {
            let head = romanLabel.map { "\(prefix) \($0)" } ?? prefix
            if let subtitle, !subtitle.isEmpty {
                return "\(head) · \(subtitle)"
            }
            return head
        }
    }

    private static let romanMap: [(label: String, value: Int)] = [
        ("Ⅰ", 1), ("Ⅱ", 2), ("Ⅲ", 3), ("Ⅳ", 4), ("Ⅴ", 5),
        ("Ⅵ", 6), ("Ⅶ", 7), ("Ⅷ", 8), ("Ⅸ", 9), ("Ⅹ", 10),
    ]
    private static let asciiRomanMap: [String: Int] = [
        "i": 1, "ii": 2, "iii": 3, "iv": 4, "v": 5, "vi": 6, "vii": 7, "viii": 8, "ix": 9, "x": 10,
    ]
    private static let bracketGroupRegex = try! NSRegularExpression(pattern: #"[\[\【]([^\]\】]+)[\]\】]"#)  // l10n-ignore: bracket delimiters

    public static func romanString(for number: Int) -> String? {
        romanMap.first(where: { $0.value == number })?.label
    }

    /// Parses part number and subtitle from a film filename such as `【Ⅰ 起源】【01】.mkv`,
    /// `【Ⅳ 复活的星环】.mkv`, `[VCB-Studio] X Movie 01 [1080p].mkv`, or `星环战记 剧场版Ⅳ 归途.mkv`.
    public static func parseFilmDescriptor(from url: URL, seriesTitles: [String] = []) -> ParsedFilmDescriptor {
        let rawStem = url.deletingPathExtension().lastPathComponent
        let quotedStrip: (ordinal: Int, inner: String, cleaned: String)? = {
            guard !MediaTitleParser.isAudioFileName(url.lastPathComponent) else { return nil }
            return MediaTitleParser.extractQuotedListOrdinal(from: rawStem)
        }()
        let stem = quotedStrip?.cleaned ?? rawStem
        let range = NSRange(stem.startIndex..., in: stem)
        let bracketMatches = bracketGroupRegex.matches(in: stem, range: range)

        // Check whether there is meaningful non-bracket title text outside bracket groups.
        // For quoted-ordinal stems, derive `outsideBrackets` from the quoted inner text so
        // unbracketed trailing tags (e.g. `2004 1080p`) never leak into `subtitle`, while
        // `stem` keeps the full cleaned tail so trailing bracketed descriptors (`[02]`, `[Ⅰ 起源]`) are seen.
        let outsideSource = quotedStrip?.inner ?? stem
        let outsideRange = NSRange(outsideSource.startIndex..., in: outsideSource)
        let outsideBrackets = bracketGroupRegex
            .stringByReplacingMatches(in: outsideSource, range: outsideRange, withTemplate: " ")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-–—_·・/")))  // l10n-ignore: delimiter chars

        var cachedLeafParsed: ParsedMediaTitle?
        func parsedForLeaf() -> ParsedMediaTitle {
            if let cachedLeafParsed { return cachedLeafParsed }
            // Parse quoted-ordinal leaves without folder context so folder-promoted `listOrdinal`
            // never leaks back into `partNumber` outside `Movies/`.
            let parsed = quotedStrip.map { MediaTitleParser.parse(name: $0.cleaned, isFolder: false) }
                ?? MediaTitleParser.parse(url: url)
            cachedLeafParsed = parsed
            return parsed
        }
        var didLoadURLSubfolderTitle = false
        var cachedURLSubfolderTitle: String?
        func fallbackSubfolderTitle(using parsed: ParsedMediaTitle) -> String? {
            guard quotedStrip != nil else { return parsed.subfolderTitle }
            if !didLoadURLSubfolderTitle {
                cachedURLSubfolderTitle = MediaTitleParser.parse(url: url).subfolderTitle
                didLoadURLSubfolderTitle = true
            }
            return cachedURLSubfolderTitle
        }

        var partNumber: Int?
        var subtitle: String?

        if !outsideBrackets.isEmpty {
            // Non-bracket text exists (e.g. `[VCB-Studio] X Movie 01 [1080p]`): parse `outsideBrackets` first
            // so MediaTitleParser does not strip a trailing installment number (`01`) as an episode number.
            let outsideIsOpaqueDigits = outsideBrackets.allSatisfy({ $0.isASCII && $0.isNumber })
            if !outsideIsOpaqueDigits {
                let (outsidePart, outsideSub) = extractLeadingPartAndSubtitle(outsideBrackets, seriesTitles: seriesTitles)
                if let outsidePart { partNumber = outsidePart }
                if let outsideSub, !outsideSub.isEmpty { subtitle = outsideSub }
            }

            let parsed = parsedForLeaf()
            if partNumber == nil, let p = parsed.part { partNumber = p }
            if subtitle == nil, let sub = fallbackSubfolderTitle(using: parsed), !sub.isEmpty, MediaTitleParser.weakUnitFolderLabel(sub) == nil {
                subtitle = sub
            }
            if partNumber == nil || subtitle == nil, !parsed.title.isEmpty,
               !parsed.title.allSatisfy({ $0.isASCII && $0.isNumber }) {
                let (parsedPart, cleanedSub) = extractLeadingPartAndSubtitle(parsed.title, seriesTitles: seriesTitles)
                if partNumber == nil, let parsedPart { partNumber = parsedPart }
                if subtitle == nil, let cleanedSub, !cleanedSub.isEmpty { subtitle = cleanedSub }
            }
            if partNumber == nil, let ep = parsed.episode, (1...20).contains(ep) { partNumber = ep }

            // Still inspect non-leading bracket groups for a numeric/part slot (e.g. `[01]`, `【02】`).
            let leadingIsReleaseGroup = bracketMatches.first.map { $0.range.location == 0 } ?? false
            for (index, match) in bracketMatches.enumerated() {
                if index == 0, leadingIsReleaseGroup { continue }
                guard let innerRange = Range(match.range(at: 1), in: stem) else { continue }
                let raw = String(stem[innerRange]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !raw.isEmpty, !MediaTitleParser.isSeasonEpisodeOrTechnicalBracketGroup(raw) else { continue }
                if partNumber == nil, raw.allSatisfy({ $0.isASCII && $0.isNumber }), let num = Int(raw), (1...20).contains(num) {
                    partNumber = num
                } else if partNumber == nil {
                    let (bPart, _) = extractLeadingPartAndSubtitle(raw, seriesTitles: seriesTitles)
                    if let bPart { partNumber = bPart }
                }
            }
        } else if !bracketMatches.isEmpty {
            // Entire filename consists of bracket groups (e.g. `【Ⅰ 起源】【01】` or `[VCB-Studio][星环战记 剧场版 01][1080p]`).
            struct BracketSlot {
                let raw: String
                let isASCIIBracket: Bool
                let isNumeric: Bool
                let numericValue: Int?
            }
            let slots: [BracketSlot] = bracketMatches.compactMap { match in
                guard let fullRange = Range(match.range, in: stem),
                      let innerRange = Range(match.range(at: 1), in: stem) else { return nil }
                let raw = String(stem[innerRange]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !raw.isEmpty, !MediaTitleParser.isSeasonEpisodeOrTechnicalBracketGroup(raw) else { return nil }
                let numericVal: Int? = raw.allSatisfy({ $0.isASCII && $0.isNumber })
                    ? Int(raw).flatMap { (1...20).contains($0) ? $0 : nil }
                    : nil
                return BracketSlot(
                    raw: raw,
                    isASCIIBracket: stem[fullRange].hasPrefix("["),
                    isNumeric: numericVal != nil,
                    numericValue: numericVal
                )
            }
            // Skip a leading ASCII `[Group]` tag when another non-numeric bracket slot follows it and
            // slot 0 carries neither a series title nor a leading Roman/part number.
            let nonNumericCount = slots.filter { !$0.isNumeric }.count
            let skipLeadingSlot: Bool = {
                guard nonNumericCount >= 2, let first = slots.first, !first.isNumeric, first.isASCIIBracket else { return false }
                let (firstPart, _) = extractLeadingPartAndSubtitle(first.raw, seriesTitles: seriesTitles)
                if firstPart != nil { return false }
                let matchesSeries = seriesTitles.contains { !$0.isEmpty && foldedTitle(first.raw, containsSeriesTitle: $0) }
                return !matchesSeries
            }()

            for (idx, slot) in slots.enumerated() {
                if idx == 0, skipLeadingSlot { continue }
                if let num = slot.numericValue {
                    if partNumber == nil { partNumber = num }
                    continue
                }
                let (parsedPart, cleanedSub) = extractLeadingPartAndSubtitle(slot.raw, seriesTitles: seriesTitles)
                if let parsedPart, partNumber == nil { partNumber = parsedPart }
                if subtitle == nil, let cleanedSub, !cleanedSub.isEmpty {
                    subtitle = cleanedSub
                }
            }
        }

        // Always attempt MediaTitleParser fallback when either subtitle or part number is still missing.
        if subtitle == nil || partNumber == nil {
            let parsed = parsedForLeaf()
            if partNumber == nil, let parsedPart = parsed.part { partNumber = parsedPart }
            if subtitle == nil, let sub = fallbackSubfolderTitle(using: parsed), !sub.isEmpty, MediaTitleParser.weakUnitFolderLabel(sub) == nil {
                subtitle = sub
            }
            let candidate = !parsed.title.isEmpty ? parsed.title : (outsideBrackets.allSatisfy({ $0.isASCII && $0.isNumber }) ? "" : outsideBrackets)
            if !candidate.isEmpty, !candidate.allSatisfy({ $0.isASCII && $0.isNumber }) {
                let (parsedPart, cleanedSub) = extractLeadingPartAndSubtitle(candidate, seriesTitles: seriesTitles)
                if partNumber == nil, let parsedPart { partNumber = parsedPart }
                if subtitle == nil, let cleanedSub, !cleanedSub.isEmpty { subtitle = cleanedSub }
            }
        }

        return ParsedFilmDescriptor(
            partNumber: partNumber,
            romanLabel: partNumber.flatMap(romanString(for:)),
            subtitle: subtitle
        )
    }

    private static let trailingPartRegex = try! NSRegularExpression(
        pattern: #"(?:^|[\s:：\-–—·・/])(?:part\s*0*([1-9]|1[0-9]|20)|第\s*([0-9]{1,2})\s*[部篇]|0*([1-9]|1[0-9]|20))$"#,  // l10n-ignore: filename vocabulary
        options: [.caseInsensitive]
    )

    private static func extractLeadingPartAndSubtitle(_ raw: String, seriesTitles: [String]) -> (Int?, String?) {
        var work = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !work.isEmpty else { return (nil, nil) }

        // Strip leading series title if present.
        let sortedSeries = seriesTitles
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .sorted { $0.count > $1.count }
        let trimChars = CharacterSet(charactersIn: " :：-–—·・/")  // l10n-ignore: delimiter chars
        let finalTrimChars = CharacterSet(charactersIn: " :：-–—·・/[]【】")  // l10n-ignore: delimiter chars
        var strippedPrefix = false
        for series in sortedSeries {
            if work.lowercased().hasPrefix(series.lowercased()) {
                let tail = String(work.dropFirst(series.count)).trimmingCharacters(in: trimChars)
                if !tail.isEmpty { work = tail; strippedPrefix = true; break }
            }
        }
        // Strip leading theatrical markers ("剧场版", "电影版", "Movie", "The Movie").
        var strippedTheatrical = false
        for marker in ["剧场版", "劇場版", "电影版", "電影版", "The Movie", "Movie", "the movie", "movie"] {  // l10n-ignore: filename vocabulary, never shown
            if work.lowercased().hasPrefix(marker.lowercased()) {
                let tail = String(work.dropFirst(marker.count)).trimmingCharacters(in: trimChars)
                if !tail.isEmpty { work = tail; strippedTheatrical = true; break }
                // Bare theatrical marker with nothing after it yields no subtitle.
                return (nil, nil)
            }
        }

        var foundPart: Int?
        // Check leading Unicode Roman numeral (`Ⅰ`, `Ⅱ`, `Ⅲ`, `Ⅳ`, ...).
        for (label, value) in romanMap where work.hasPrefix(label) {
            foundPart = value
            work = String(work.dropFirst(label.count)).trimmingCharacters(in: trimChars)
            break
        }
        // Check leading ASCII Roman numeral token (`I`, `II`, `III`, `IV`) or Arabic part (`Part 2`, `01`, `01 Subtitle`).
        if foundPart == nil {
            let parts = work.split(maxSplits: 1, whereSeparator: { $0.isWhitespace || ":：-–—·・/".contains($0) })  // l10n-ignore: delimiter chars
            if let first = parts.first {
                let firstLower = first.lowercased()
                if let val = asciiRomanMap[firstLower] {
                    foundPart = val
                    work = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: trimChars) : ""
                } else if firstLower == "part", parts.count > 1 {
                    let rest = String(parts[1]).trimmingCharacters(in: trimChars)
                    let subParts = rest.split(maxSplits: 1, whereSeparator: { $0.isWhitespace || ":：-–—·・/".contains($0) })  // l10n-ignore: delimiter chars
                    if let numTok = subParts.first, numTok.allSatisfy({ $0.isASCII && $0.isNumber }),
                       let val = Int(numTok), (1...20).contains(val) {
                        foundPart = val
                        work = subParts.count > 1 ? String(subParts[1]).trimmingCharacters(in: trimChars) : ""
                    }
                } else if first.allSatisfy({ $0.isASCII && $0.isNumber }), let val = Int(first), (1...20).contains(val),
                          (parts.count > 1 || strippedTheatrical || strippedPrefix) {
                    foundPart = val
                    work = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: trimChars) : ""
                }
            }
        }
        // Also extract a trailing part number when a subtitle precedes it (e.g. `Movie 01` if series title was unknown).
        if foundPart == nil, !work.isEmpty {
            let nsRange = NSRange(work.startIndex..., in: work)
            if let match = trailingPartRegex.firstMatch(in: work, range: nsRange),
               let fullRange = Range(match.range, in: work) {
                for groupIdx in 1...3 {
                    if let r = Range(match.range(at: groupIdx), in: work), let val = Int(work[r]), (1...20).contains(val) {
                        foundPart = val
                        let prefix = String(work[..<fullRange.lowerBound]).trimmingCharacters(in: trimChars)
                        // Strip any trailing "Movie" / "剧场版" left before the part number.
                        var trimmedPrefix = prefix
                        for marker in ["剧场版", "劇場版", "电影版", "電影版", "The Movie", "Movie"] {  // l10n-ignore: filename vocabulary
                            if trimmedPrefix.lowercased().hasSuffix(marker.lowercased()) {
                                trimmedPrefix = String(trimmedPrefix.dropLast(marker.count)).trimmingCharacters(in: trimChars)
                                break
                            }
                        }
                        work = trimmedPrefix
                        break
                    }
                }
            }
        }
        let cleaned = work.trimmingCharacters(in: finalTrimChars)
        // Never return the bare series title itself as a film subtitle.
        if !cleaned.isEmpty, sortedSeries.contains(where: { foldForComparison($0) == foldForComparison(cleaned) }) {
            return (foundPart, nil)
        }
        return (foundPart, cleaned.isEmpty ? nil : cleaned)
    }

    // MARK: Character helpers

    private static func isIdeograph(_ scalar: Unicode.Scalar) -> Bool {
        (0x3400...0x4DBF).contains(scalar.value)
            || (0x4E00...0x9FFF).contains(scalar.value)
            || (0xF900...0xFAFF).contains(scalar.value)
            || (0x20000...0x2FA1F).contains(scalar.value)
    }

    fileprivate static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
        isIdeograph(scalar)
            || (0x3040...0x30FF).contains(scalar.value)
            || (0xAC00...0xD7AF).contains(scalar.value)
    }
}

// MARK: - Composite Title Acceptance Rule (D2.4)

/// Anchor + unit context carried by queries whose title was composed from an enclosing series folder and a subfolder
/// (`时轨之门 0`, `时轨之门 雾港的回声`, `时轨之门 静默星图的计算`). Enforces the strict D2.4 acceptance rule across
/// Home, Drive Browser, and Series Page unit resolution.
public struct CompositeTitleContext: Hashable, Sendable {
    public var anchorTitles: [String]
    public var anchorYear: Int?
    public var unitTitle: String

    public init(anchorTitles: [String], anchorYear: Int? = nil, unitTitle: String) {
        self.anchorTitles = anchorTitles
        self.anchorYear = anchorYear
        self.unitTitle = unitTitle
    }

    public init?(parsed: ParsedMediaTitle) {
        guard let anchor = parsed.enclosingSeriesTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
              !anchor.isEmpty,
              let unit = parsed.subfolderTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
              !unit.isEmpty else { return nil }
        self.anchorTitles = [anchor]
        self.anchorYear = parsed.enclosingSeriesYear
        self.unitTitle = unit
    }

    /// Shared S4 helper called by Home, Drive Browser, and Series Page: enriches a composite query's
    /// `anchorTitles` with stored match titles (`matched_title`, `original_title`) for the enclosing series folder.
    public static func enriched(
        for parsed: ParsedMediaTitle,
        store: ArtworkStore?,
        extraAnchorTitles: [String] = []
    ) -> CompositeTitleContext? {
        guard var context = CompositeTitleContext(parsed: parsed) else { return nil }
        let stored = store?.storedAnchorTitles(
            enclosingTitle: parsed.enclosingSeriesTitle ?? "",
            enclosingYear: parsed.enclosingSeriesYear
        ) ?? []
        var seen = Set(context.anchorTitles.map(ArtworkTitleMatcher.normalize))
        for raw in stored + extraAnchorTitles {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let norm = ArtworkTitleMatcher.normalize(trimmed)
            if !norm.isEmpty && seen.insert(norm).inserted {
                context.anchorTitles.append(trimmed)
            }
        }
        return context
    }
}

/// D2.4 acceptance rule for composite titles (`<anchor> <unit>`) on Home, Drive Browser, and Series Page.
/// Never uses fuzzy similarity ratios or suffix overlap; never accepts a candidate equal to the anchor itself.
public enum CompositeTitleRule {
    public enum MatchQuality: Int, Comparable, Sendable {
        case contained = 1
        case prefix = 2
        case exact = 3

        public static func < (lhs: MatchQuality, rhs: MatchQuality) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    private static let leadingTheatricalCompactPrefixes: [String] = [
        "剧场版", "电影版", "映画", "themovie", "movie"  // l10n-ignore: title matching vocabulary, never shown
    ]

    /// Width-folds, case-folds, Traditional->Simplified folds, strips Latin diacritics, and drops spaces & punctuation.
    public static func normalize(_ text: String) -> String {
        let stripped = ArtworkTitleMatcher.stripTrailingYear(text)
        let folded = SeriesFilmRules.foldForComparison(stripped)
        var out = ""
        out.reserveCapacity(folded.count)
        for ch in folded where ch.isLetter || ch.isNumber {
            out.append(ch)
        }
        return out
    }

    public static func accepts(
        anchorTitles: [String],
        anchorYear: Int?,
        unitTitle: String,
        candidateNames: [String],
        candidateYear: Int?
    ) -> Bool {
        evaluate(
            anchorTitles: anchorTitles,
            anchorYear: anchorYear,
            unitTitle: unitTitle,
            candidateNames: candidateNames,
            candidateYear: candidateYear
        ) != nil
    }

    public static func evaluate(
        anchorTitles: [String],
        anchorYear: Int?,
        unitTitle: String,
        candidateNames: [String],
        candidateYear: Int?
    ) -> MatchQuality? {
        if let anchorYear, let candidateYear, candidateYear < anchorYear - 1 {
            return nil
        }
        let normUnit = normalize(unitTitle)
        guard !normUnit.isEmpty else { return nil }

        let normAnchors = Array(Set(anchorTitles.map(normalize).filter { !$0.isEmpty }))
            .sorted { $0.count > $1.count }
        guard !normAnchors.isEmpty else { return nil }

        let normCandidateNames = candidateNames.map(normalize).filter { !$0.isEmpty }
        guard !normCandidateNames.isEmpty else { return nil }

        // Never accept a result whose title equals the anchor itself (`时轨之门 0` must never resolve to `时轨之门`).
        if normCandidateNames.contains(where: { normAnchors.contains($0) }) {
            return nil
        }

        let isWeakUnit = MediaTitleParser.weakUnitFolderLabel(unitTitle) != nil
        let weakUnitNumber = MediaTitleParser.weakUnitNumericValue(unitTitle)
        let weakUnitForms: [(norm: String, isDigits: Bool)] = {
            var forms: [(String, Bool)] = [(normUnit, normUnit.allSatisfy { $0.isASCII && $0.isNumber })]
            if let n = weakUnitNumber, n >= 2, let roman = MediaTitleParser.romanNumeral(for: n)?.lowercased() {
                let digitStr = String(n)
                if !forms.contains(where: { $0.0 == digitStr }) { forms.append((digitStr, true)) }
                if !forms.contains(where: { $0.0 == roman }) { forms.append((roman, false)) }
            }
            return forms
        }()
        var cjkCount = 0
        var latinCount = 0
        for scalar in normUnit.unicodeScalars {
            if SeriesFilmRules.isCJK(scalar) { cjkCount += 1 }
            else if scalar.value < 0x0250, CharacterSet.alphanumerics.contains(scalar) { latinCount += 1 }
        }
        let hasSubstantialLength = (cjkCount >= 3 || latinCount >= 4)

        let spacedAnchors = anchorTitles
            .map { SeriesFilmRules.foldPreservingRomanBoundary(ArtworkTitleMatcher.stripTrailingYear($0)) }
            .filter { !$0.isEmpty }
            .sorted { $0.count > $1.count }

        var best: MatchQuality?
        func record(_ q: MatchQuality) {
            if let existing = best {
                if q > existing { best = q }
            } else {
                best = q
            }
        }

        for rawName in candidateNames {
            let strippedRaw = ArtworkTitleMatcher.stripTrailingYear(rawName)
            let normFull = normalize(strippedRaw)
            guard !normFull.isEmpty else { continue }

            var forms = [normFull]
            for prefix in leadingTheatricalCompactPrefixes where normFull.hasPrefix(prefix) && normFull.count > prefix.count {
                forms.append(String(normFull.dropFirst(prefix.count)))
            }

            for form in forms {
                for normAnchor in normAnchors {
                    guard form.hasPrefix(normAnchor) else { continue }
                    let tail = String(form.dropFirst(normAnchor.count))
                    guard !tail.isEmpty else { continue }
                    if weakUnitForms.contains(where: { tail == $0.norm }) {
                        record(.exact)
                        continue
                    }
                    if isWeakUnit {
                        for formEntry in weakUnitForms where tail.hasPrefix(formEntry.norm) {
                            if hasWeakUnitBoundary(rawName: strippedRaw, spacedAnchors: spacedAnchors, normTail: tail, normUnit: formEntry.norm, isDigitsUnit: formEntry.isDigits) {
                                record(.prefix)
                            }
                        }
                    }
                    if hasSubstantialLength, tail.contains(normUnit) {
                        record(.contained)
                    }
                }
            }
        }
        return best
    }

    private static func hasWeakUnitBoundary(
        rawName: String,
        spacedAnchors: [String],
        normTail: String,
        normUnit: String,
        isDigitsUnit: Bool
    ) -> Bool {
        let rest = normTail.dropFirst(normUnit.count)
        guard let nextCompact = rest.first else { return true }
        if isDigitsUnit {
            // Digit boundary: `"0"` matches `"0: ..."` / `"0剧场版"` but NEVER `"01"` or `"00"`.
            return !(nextCompact.isASCII && nextCompact.isNumber)
        }
        // Roman numeral boundary: check the spaced folded tail so `"II: Rebellion"` passes while `"III"` fails.
        let spaced = SeriesFilmRules.foldPreservingRomanBoundary(rawName)
        let delimiters = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ":：-–—·・/／~～,，(（[【「『"))  // l10n-ignore: delimiters
        for anchor in spacedAnchors {
            if let range = spaced.range(of: anchor) {
                let rawTail = String(spaced[range.upperBound...]).trimmingCharacters(in: delimiters)
                if rawTail.hasPrefix(normUnit) {
                    let after = rawTail.dropFirst(normUnit.count)
                    guard let ch = after.first else { return true }
                    return !(ch.isASCII && ch.isLetter)
                }
            }
        }
        return !(nextCompact.isASCII && nextCompact.isLetter)
    }
}

// MARK: - Role-Word Unit Vocabulary (Addendum A3)

/// Relation role words where a subfolder name describes its relation to the anchor series rather than a title (A3).
public enum UnitRoleWord: String, Hashable, Sendable {
    case specials
    case prequel
    case sequel
    case sideStory
    case recap

    private static let specialsWords: Set<String> = [
        "special", "specials", "sp", "sps", "ova", "ovas", "oad", "oads",
        "特别篇", "特典", "番外", "番外篇"  // l10n-ignore: folder vocabulary, never shown
    ]
    private static let prequelWords: Set<String> = [
        "前传", "前篇", "前章", "前日谈", "prequel"  // l10n-ignore: folder vocabulary, never shown
    ]
    private static let sequelWords: Set<String> = [
        "后传", "续篇", "续集", "续章", "新篇", "新章", "后篇", "完结篇", "终章", "最终章", "sequel"  // l10n-ignore: folder vocabulary, never shown
    ]
    private static let sideStoryWords: Set<String> = [
        "外传", "别传", "衍生", "spin-off", "spinoff", "gaiden"  // l10n-ignore: folder vocabulary, never shown
    ]
    private static let recapWords: Set<String> = [
        "总集篇", "recap"  // l10n-ignore: folder vocabulary, never shown
    ]

    /// Normalizes (trim, width-fold, Traditional -> Simplified, lowercase) and matches the whole folder name.
    public static func classify(_ rawFolderName: String) -> UnitRoleWord? {
        let trimmed = rawFolderName
            .precomposedStringWithCompatibilityMapping
            .replacingOccurrences(of: "\u{3000}", with: " ")  // l10n-ignore: ideographic space normalization, never shown
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let folded = SeriesFilmRules.foldForComparison(trimmed)
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        if specialsWords.contains(folded) { return .specials }
        if prequelWords.contains(folded) { return .prequel }
        if sequelWords.contains(folded) { return .sequel }
        if sideStoryWords.contains(folded) { return .sideStory }
        if recapWords.contains(folded) { return .recap }
        return nil
    }

    /// Bangumi `GET /v0/subjects/{id}/subjects` `relation` values matching this role word (A3).
    public var bangumiRelationValues: Set<String> {
        switch self {
        case .prequel: return ["前传"]  // l10n-ignore: Bangumi API relation value
        case .sequel: return ["续集"]  // l10n-ignore: Bangumi API relation value
        case .sideStory, .specials: return ["番外篇", "衍生"]  // l10n-ignore: Bangumi API relation values
        case .recap: return ["总集篇"]  // l10n-ignore: Bangumi API relation value
        }
    }
}
