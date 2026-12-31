import Foundation

// What the detail page of a drive item is made of (drive-browser spec 5.1, 5.2): a `TitleDetailLocal` built from the folder listing alone,
// the facts the page shows besides it, and the texts that differ from a library title. Pure: no view, no clock, no I/O.

/// Builds the detail page's reading of a folder from its listing (`DriveTitleDetailSource` in spec 5.1).
struct DriveTitleDetailSource {
    struct Input {
        /// The drive's display name (the first crumb of the path).
        var driveName: String
        /// The names of the folders below the source, the farthest first, the folder being listed last: the parser's context.
        var folderNames: [String]
        var entries: [NetworkShareEntry]
        var clicked: NetworkShareEntry
        /// The stable, secret-free URL of a media entry; nil when it has none.
        var stableURL: (NetworkShareEntry) -> URL?
        var watch: (NetworkShareEntry) -> DriveWatchState?
        /// The unit decisions (`split` or `merge`) of the series' anchor key, by folder season (070 decision 1). The anchor key is the
        /// page's own title key before the scope applies (`MediaTitleParser.titleKey` of the series title and year). History off still
        /// reads them; nothing here writes.
        var unitDecisions: [Int: SeriesUnitDecision] = [:]
        /// Reads the decisions of the anchor key `make` computes (the browser's shared store), used when `unitDecisions` is empty.
        /// The key is only known inside `make`, so the browser hands over the lookup instead of the values.
        var unitDecisionsFor: (@Sendable (String) -> [Int: SeriesUnitDecision])? = nil
    }

    struct Snapshot: Sendable {
        var driveName: String
        var folderNames: [String]
        var entries: [NetworkShareEntry]
        var clicked: NetworkShareEntry
        var stableURLs: [URL: URL]
        var watchStates: [URL: DriveWatchState]
        var unitDecisions: [Int: SeriesUnitDecision] = [:]
        var unitDecisionsFor: (@Sendable (String) -> [Int: SeriesUnitDecision])? = nil
    }

    struct Output: Sendable {
        var local: TitleDetailLocal
        var driveName: String
        var folderTitle: String
        /// The size in bytes of each file, by file id.
        var sizes: [Int64: Int64]
        /// The listing entry of each file, by file id.
        var entries: [Int64: NetworkShareEntry]
        /// The names of the subtitle files that share the clicked video's name.
        var sidecars: [String]
        /// What the online lookup asks about (title, kind, year); nil for a file the parser does not recognise.
        var query: DriveLookupQuery?
        /// The season the lookup's episode titles are asked for.
        var season: Int?
        /// The seed and the title of the generated poster: the series (else the folder), so that the page and its tiles share one look.
        var posterSeed: String
        var posterTitle: String

        var pinnedFile: TitleDetailFile? { local.files.first { $0.id == local.pinnedFileID } }
    }

    /// Builds the reading off the main actor when the folder is large, keeping the main actor free for thousands of entries.
    static func makeAsync(_ snapshot: Snapshot) async -> Output? {
        guard DriveEntryArranger.isLarge(snapshot.entries.count) else { return make(snapshot) }
        return await Task.detached(priority: .userInitiated) {
            Self.make(snapshot)
        }.value
    }

    static func make(_ snapshot: Snapshot) -> Output? {
        make(Input(driveName: snapshot.driveName, folderNames: snapshot.folderNames, entries: snapshot.entries, clicked: snapshot.clicked,
                   stableURL: { snapshot.stableURLs[$0.id] }, watch: { snapshot.watchStates[$0.id] },
                   unitDecisions: snapshot.unitDecisions, unitDecisionsFor: snapshot.unitDecisionsFor))
    }

    struct FolderSnapshot: Sendable {
        var folderNames: [String]
        var entries: [NetworkShareEntry]
        var stableURLs: [URL: URL]
        var unitDecisions: [Int: SeriesUnitDecision] = [:]
        var unitDecisionsFor: (@Sendable (String) -> [Int: SeriesUnitDecision])? = nil
    }

    private struct FolderContext {
        let itemKind: DriveItemKind
        let siblings: [NetworkShareEntry]
        let folderName: String
        let folder: ParsedMediaTitle
        let folderSeason: Int?
        let parsed: [URL: ParsedMediaTitle]
        let numbered: [NetworkShareEntry]
        let sample: ParsedMediaTitle?
        let seriesRep: ParsedMediaTitle
    }

    private struct Reading {
        let siblings: [NetworkShareEntry]
        let folderName: String
        let parsed: [URL: ParsedMediaTitle]
        let kind: TitleDetailKind
        let year: Int?
        let rawDisplayTitle: String
        let anchorTitleKey: String?
        let decisions: [Int: SeriesUnitDecision]
        let splitDecision: SeriesUnitDecision?
        let unitScope: SeriesUnitScope?
        let displayTitle: String
        let pageYear: Int?
        let season: Int
        let query: DriveLookupQuery?
    }

    /// The detail page and the folder's stored-still lookup use the same parser, kind and unit decision.
    /// No file-size/read-state work is needed to build just the query.
    static func query(_ input: Input) -> DriveLookupQuery? {
        reading(input)?.query
    }

    /// Computes the detail page's lookup query for every requested entry in a folder while parsing
    /// the folder's video names once and reading unit decisions at most once per unique anchor key.
    static func queries(
        in snapshot: FolderSnapshot,
        for targets: [NetworkShareEntry],
        parse: (String, Bool, [String]) -> ParsedMediaTitle = { MediaTitleParser.parse(name: $0, isFolder: $1, parents: $2) }
    ) -> [URL: DriveLookupQuery] {
        let eligible = targets.filter { $0.kind == .media && DriveItemKind($0) == .video && snapshot.stableURLs[$0.id] != nil }
        guard !eligible.isEmpty else { return [:] }
        let context = folderContext(itemKind: .video, folderNames: snapshot.folderNames, entries: snapshot.entries, parse: parse)
        var decisionsCache: [String: [Int: SeriesUnitDecision]] = [:]
        var result: [URL: DriveLookupQuery] = Dictionary(minimumCapacity: eligible.count)
        for entry in eligible {
            if let q = reading(clicked: entry, folderNames: snapshot.folderNames, context: context,
                               unitDecisions: snapshot.unitDecisions, unitDecisionsFor: snapshot.unitDecisionsFor,
                               decisionsCache: &decisionsCache, parse: parse).query {
                result[entry.id] = q
            }
        }
        return result
    }

    /// Runs `queries(in:for:)` off the main actor from a value snapshot taken on the main actor.
    static func queriesAsync(in snapshot: FolderSnapshot, for targets: [NetworkShareEntry]) async -> [URL: DriveLookupQuery] {
        guard !targets.isEmpty else { return [:] }
        return await Task.detached(priority: .utility) {
            guard !Task.isCancelled else { return [:] }
            return Self.queries(in: snapshot, for: targets)
        }.value
    }

    private static func folderContext(
        itemKind: DriveItemKind,
        folderNames: [String],
        entries: [NetworkShareEntry],
        parse: (String, Bool, [String]) -> ParsedMediaTitle
    ) -> FolderContext {
        let siblings = entries.filter { $0.kind == .media && DriveItemKind($0) == itemKind }
        let folderName = folderNames.last ?? ""
        let parents = Array(folderNames.dropLast())
        let folder = parse(folderName, true, parents)
        let folderSeason = MediaTitleParser.seasonNumber(ofFolderName: folderName)
        var parsed: [URL: ParsedMediaTitle] = Dictionary(minimumCapacity: siblings.count)
        for entry in siblings { parsed[entry.id] = parse(entry.name, false, folderNames) }
        let numbered = siblings.filter { parsed[$0.id]?.episode != nil }
        let sample = numbered.compactMap({ parsed[$0.id] }).first(where: { !$0.title.isEmpty }) ?? numbered.first.flatMap { parsed[$0.id] }
        let seriesRep: ParsedMediaTitle = {
            if let sample, !sample.title.isEmpty { return sample }
            return folder
        }()
        return FolderContext(itemKind: itemKind, siblings: siblings, folderName: folderName, folder: folder,
                             folderSeason: folderSeason, parsed: parsed, numbered: numbered, sample: sample, seriesRep: seriesRep)
    }

    private static func reading(_ input: Input) -> Reading? {
        let clicked = input.clicked
        guard clicked.kind == .media, input.stableURL(clicked) != nil else { return nil }
        let clickedKind = DriveItemKind(clicked)
        let parse: (String, Bool, [String]) -> ParsedMediaTitle = { MediaTitleParser.parse(name: $0, isFolder: $1, parents: $2) }
        let context = folderContext(itemKind: clickedKind, folderNames: input.folderNames, entries: input.entries, parse: parse)
        var decisionsCache: [String: [Int: SeriesUnitDecision]] = [:]
        return reading(clicked: clicked, folderNames: input.folderNames, context: context,
                       unitDecisions: input.unitDecisions, unitDecisionsFor: input.unitDecisionsFor,
                       decisionsCache: &decisionsCache, parse: parse)
    }

    private static func reading(
        clicked: NetworkShareEntry,
        folderNames: [String],
        context: FolderContext,
        unitDecisions: [Int: SeriesUnitDecision],
        unitDecisionsFor: (@Sendable (String) -> [Int: SeriesUnitDecision])?,
        decisionsCache: inout [String: [Int: SeriesUnitDecision]],
        parse: (String, Bool, [String]) -> ParsedMediaTitle
    ) -> Reading {
        let clickedKind = context.itemKind
        let siblings = context.siblings
        let folderName = context.folderName
        let folder = context.folder
        let parsed = context.parsed
        let clickedParse = parsed[clicked.id] ?? parse(clicked.name, false, folderNames)
        let numbered = context.numbered

        let kind: TitleDetailKind
        if clickedKind == .video, numbered.count >= 2 { kind = .series }
        else if clickedKind == .video, clickedParse.kind == .movie { kind = .film }
        else { kind = .other }

        let sample = context.sample
        let seriesRep = context.seriesRep
        let seriesTitle = seriesRep.title
        let year: Int? = {
            switch kind {
            case .series: return seriesRep.year ?? folder.year
            case .film: return clickedParse.year
            case .other: return clickedParse.year ?? folder.year
            }
        }()
        let rawDisplayTitle: String
        switch kind {
        case .series: rawDisplayTitle = seriesTitle.isEmpty ? DriveItemText.baseName(clicked.name) : seriesTitle
        case .film: rawDisplayTitle = clickedParse.title.isEmpty ? DriveItemText.baseName(clicked.name) : clickedParse.title
        case .other: rawDisplayTitle = DriveItemText.baseName(clicked.name)
        }
        // The page's key before any unit scope: the anchor key `K` the decisions are stored under.
        let anchorTitleKey: String? = (kind != .other && !rawDisplayTitle.isEmpty)
            ? MediaTitleParser.titleKey(title: rawDisplayTitle, year: year) : nil
        let decisions: [Int: SeriesUnitDecision] = {
            guard kind == .series, let anchorTitleKey, !anchorTitleKey.isEmpty else { return [:] }
            if !unitDecisions.isEmpty { return unitDecisions }
            if let cached = decisionsCache[anchorTitleKey] { return cached }
            let loaded = unitDecisionsFor?(anchorTitleKey) ?? [:]
            decisionsCache[anchorTitleKey] = loaded
            return loaded
        }()
        // 070 decision 1: a folder whose season N >= 2 carries a `split` decision is a work of its own. Its page reads exactly this
        // folder as season 1 of the decision's entry and never lists its siblings (the unit discovery is skipped for it).
        let splitDecision: SeriesUnitDecision? = {
            guard kind == .series, let anchorTitleKey, !anchorTitleKey.isEmpty,
                  let folderSeason = context.folderSeason, folderSeason >= 2,
                  let decision = decisions[folderSeason], decision.isSplit,
                  decision.anchorKey == anchorTitleKey else { return nil }
            return decision
        }()
        let unitScope: SeriesUnitScope? = splitDecision.flatMap { SeriesUnitScope(anchorKey: $0.anchorKey, season: $0.season) }
        let unitTitleRaw: String? = splitDecision.map { decision in
            if let matched = decision.matchedTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !matched.isEmpty { return matched }
            if let alternate = seriesRep.alternateTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !alternate.isEmpty { return alternate }
            return rawDisplayTitle
        }
        let displayTitle = FlayerDisplayText.displayName(unitTitleRaw ?? rawDisplayTitle)
        let pageYear: Int? = splitDecision.map { $0.matchedYear } ?? year
        let season = unitScope != nil ? 1 : (folder.season ?? sample?.season ?? 1)

        let query: DriveLookupQuery? = {
            switch kind {
            case .series:
                if let unitScope, let splitDecision {
                    // The unit resolves by the decision's entry, never by a name search: the query carries the unit key and the
                    // decision's own title and year (nothing of the folder or the files).
                    var cleaned = seriesRep
                    cleaned.title = unitTitleRaw ?? rawDisplayTitle
                    cleaned.alternateTitle = nil
                    cleaned.year = splitDecision.matchedYear
                    cleaned.enclosingSeriesTitle = nil
                    cleaned.subfolderTitle = nil
                    return DriveLookupQuery(parsed: cleaned, kind: .series, unitKey: unitScope.unitKey)
                }
                var cleaned = seriesRep
                if cleaned.year == nil { cleaned.year = year }
                return DriveLookupQuery(parsed: cleaned, kind: .series)
            case .film:
                return DriveLookupQuery(parsed: clickedParse, kind: .film)
            case .other:
                return nil
            }
        }()
        return Reading(siblings: siblings, folderName: folderName, parsed: parsed, kind: kind, year: year,
                       rawDisplayTitle: rawDisplayTitle, anchorTitleKey: anchorTitleKey, decisions: decisions,
                       splitDecision: splitDecision, unitScope: unitScope, displayTitle: displayTitle,
                       pageYear: pageYear, season: season, query: query)
    }

    /// The reading of the folder for the page opened on `input.clicked`; nil when that entry is not a media file or has no stable address.
    static func make(_ input: Input) -> Output? {
        guard let reading = reading(input) else { return nil }
        let clicked = input.clicked
        let siblings = reading.siblings, folderName = reading.folderName, parsed = reading.parsed
        let kind = reading.kind, year = reading.year, rawDisplayTitle = reading.rawDisplayTitle
        let anchorTitleKey = reading.anchorTitleKey, decisions = reading.decisions, splitDecision = reading.splitDecision
        let unitScope = reading.unitScope, displayTitle = reading.displayTitle, pageYear = reading.pageYear
        let season = reading.season
        var files: [TitleDetailFile] = []
        var sizes: [Int64: Int64] = [:]
        var byID: [Int64: NetworkShareEntry] = [:]
        for entry in siblings {
            guard let url = input.stableURL(entry) else { continue }
            let id = fileID(for: url)
            let info = parsed[entry.id] ?? ParsedMediaTitle()
            let state = input.watch(entry)
            let resolution: TitleDetailTechnicalFacts.Resolution? = {
                guard let width = state?.videoWidth, let height = state?.videoHeight, width > 0, height > 0 else { return nil }
                return .init(width: width, height: height)
            }()
            let technical = TitleDetailTechnicalFacts(container: container(of: entry.name), resolution: resolution,
                                                      audioTrackCount: state?.audioTrackCount, subtitleTrackCount: state?.subtitleTrackCount,
                                                      chapterCount: state?.chapterCount)
            let inSeries = kind == .series
            files.append(TitleDetailFile(
                id: id, url: url, title: FlayerDisplayText.displayName(entry.name),
                season: inSeries && info.episode != nil ? (unitScope != nil ? 1 : (info.season ?? season)) : nil, seasonEnd: nil,
                episode: inSeries ? info.episode : nil, episodeEnd: inSeries ? info.episodeEnd : nil,
                episodeTitle: inSeries && info.episode != nil ? info.episodeTitle : nil,
                isSpecial: false, duration: state?.duration ?? 0, resumePosition: state?.position ?? 0,
                watched: state?.watched ?? false, lastPlayed: state?.lastPlayed, technical: technical,
                // A drive file's picture comes from the picture service, keyed by its stable address.
                frameThumbnailFile: url))
            if let size = entry.size { sizes[id] = size }
            byID[id] = entry
        }
        guard let clickedURL = input.stableURL(clicked) else { return nil }
        let pinned = fileID(for: clickedURL)
        let titleKey: String
        if let unitScope { titleKey = unitScope.unitKey }
        else if kind != .other, !rawDisplayTitle.isEmpty { titleKey = MediaTitleParser.titleKey(title: rawDisplayTitle, year: year) }
        else {
            let folderURL = clickedURL.deletingLastPathComponent().absoluteString
            titleKey = "drive:" + String(DriveBrowserHash.sha256Hex(folderURL).prefix(16))
        }
        // A predecessor's page carries the decisions of its anchor so the discovery skips the split folders and offers them as related groups.
        let carriedDecisions: [Int: SeriesUnitDecision] = {
            guard kind == .series, let anchorTitleKey else { return [:] }
            if let splitDecision { return [splitDecision.season: splitDecision] }
            return decisions.filter { $0.value.anchorKey == anchorTitleKey }
        }()
        let local = TitleDetailLocal(titleKey: titleKey, displayTitle: displayTitle, year: pageYear, kind: kind, files: files,
                                     pinnedFileID: pinned, isDrive: true,
                                     isUserLocked: splitDecision?.userLocked ?? false,
                                     splitUnitScope: unitScope, unitDecisionsBySeason: carriedDecisions)
        let query = reading.query
        let seed = DriveGeneratedLabel.seed(seriesTitle: kind == .other ? nil : displayTitle, folderName: folderName)
        let safeDriveName = input.driveName.isEmpty ? "" : FlayerDisplayText.displayName(input.driveName)
        let safeFolderTitle = folderName.isEmpty ? "" : FlayerDisplayText.displayName(folderName)
        return Output(local: local, driveName: safeDriveName, folderTitle: safeFolderTitle, sizes: sizes, entries: byID,
                      sidecars: sidecars(for: clicked, in: input.entries), query: query, season: kind == .series ? season : nil,
                      posterSeed: seed, posterTitle: kind == .other ? (seed.isEmpty ? displayTitle : FlayerDisplayText.displayName(seed)) : displayTitle)
    }

    // MARK: Pieces

    /// Stable negative FNV-1a id shared with Home folder discovery (memory only: never collides with `media.id`).
    static func fileID(for stableURL: URL) -> Int64 {
        TitleDetailFile.ephemeralID(for: stableURL)
    }

    private static func container(of name: String) -> String? {
        let ext = (name as NSString).pathExtension.lowercased()
        return ext.isEmpty ? nil : ext
    }

    /// The subtitle files of the listing that share a video's base name (`Deep Sea S01E03.zh.srt` for `Deep Sea S01E03.mp4`), in listing order.
    static func sidecars(for video: NetworkShareEntry, in entries: [NetworkShareEntry]) -> [String] {
        let base = DriveItemText.baseName(video.name).lowercased()
        guard !base.isEmpty else { return [] }
        return entries.filter { entry in
            guard entry.kind == .subtitle else { return false }
            let name = entry.name.lowercased()
            return name.hasPrefix(base + ".")
        }.map(\.name)
    }
}

// MARK: - S3: Drive series detail unit discovery (60 s cache, listIfReady only, cancelled with page)

struct DriveDetailUnitDiscoveryResult: Sendable {
    var units: [TitleDetailDiscoveredUnit] = []
    var extraEpisodes: [TitleDetailFile] = []
    var entriesByID: [Int64: NetworkShareEntry] = [:]
    var sizesByID: [Int64: Int64] = [:]
    var stableSourcesByID: [Int64: MediaSource] = [:]
    var foldersByID: [Int64: DriveFolderRef] = [:]
    /// Sibling season folders whose number carries a `split` decision (070 decision 1): the predecessor's related groups.
    var splitSeasonUnits: [DriveDetailSplitSeasonUnit] = []

    var isEmpty: Bool { units.isEmpty && extraEpisodes.isEmpty && splitSeasonUnits.isEmpty }
}

/// One sibling season folder that is a work of its own after a split decision: its files read as season 1 (episode numbers unchanged).
struct DriveDetailSplitSeasonUnit: Sendable, Equatable {
    var seasonNumber: Int
    var folderName: String
    var folderURL: URL
    var files: [TitleDetailFile]
}

/// Discovers subfolder units (and sibling season folders only after at least one unit is found) under a **verified**
/// drive series root using ONLY `listIfReady` (already-connected drives; never starts QuarkFS), with the same 60 s
/// cache, 12-folder caps, and cancellation rules as Home (B1, S1, S2, S3).
final class DriveDetailUnitDiscoverer: @unchecked Sendable {
    static let cacheLifetime: TimeInterval = TitleDetailFolderDiscoverer.defaultCacheLifetime
    static let maximumCacheEntries = 64
    static let maximumUnitFolders = TitleDetailFolderDiscoverer.maximumUnitFolders
    static let maximumSeasonFolders = 12

    private struct CacheEntry {
        var entries: [NetworkShareEntry]
        var expiresAt: Date
    }

    private let lock = NSLock()
    private var cache: [DriveFolderRef: CacheEntry] = [:]
    private let cacheLifetime: TimeInterval
    private let clock: @Sendable () -> Date

    init(
        cacheLifetime: TimeInterval = DriveDetailUnitDiscoverer.cacheLifetime,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.cacheLifetime = cacheLifetime
        self.clock = clock
    }

    func clearCache() {
        lock.withLock { cache.removeAll() }
    }

    /// The series root's parse and listing when the root is verified as this page's series (the key check, else the uncontested-root
    /// check), shared by the general unit discovery and the split season discovery. Nil when the root cannot be verified or listed.
    private func verifiedRoot(
        seriesRoot: DriveFolderRef,
        seriesRootName: String,
        seriesRootAncestors: [String],
        seriesTitleKey: String,
        seriesAlternateTitle: String?,
        currentFolder: DriveFolderRef,
        currentFolderEntries: [NetworkShareEntry],
        listing: any DriveBrowserListing
    ) async -> (rootParsed: ParsedMediaTitle, rootEntries: [NetworkShareEntry], trimmedRoot: String)? {
        guard !Task.isCancelled else { return nil }
        let trimmedRoot = MediaTitleParser.trimFolderName(seriesRootName)
        guard !trimmedRoot.isEmpty,
              !SeriesFilmRules.isGenericContainerFolderName(trimmedRoot),
              !SeriesFilmRules.isStopContainerFolderName(trimmedRoot),
              MediaTitleParser.weakUnitFolderLabel(trimmedRoot) == nil else {
            return nil
        }
        let rootParsed = MediaTitleParser.parse(name: trimmedRoot, isFolder: true, parents: seriesRootAncestors)
        guard !rootParsed.title.isEmpty else { return nil }

        // B1: build the page's series keys & base keys to verify the series root the same way Home does.
        var pageKeys = Set<String>()
        var seriesBaseKeys = Set<String>()
        let trimmedSeriesKey = seriesTitleKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedSeriesKey.isEmpty, !trimmedSeriesKey.hasPrefix("drive:") {
            pageKeys.insert(trimmedSeriesKey)
            let base = SeriesFilmRules.baseKey(of: trimmedSeriesKey)
            if !base.isEmpty { seriesBaseKeys.insert(base) }
        }
        if let alt = seriesAlternateTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !alt.isEmpty {
            let altKey = MediaTitleParser.titleKey(title: alt, year: nil)
            if !altKey.isEmpty {
                pageKeys.insert(altKey)
                seriesBaseKeys.insert(SeriesFilmRules.baseKey(of: altKey))
            }
        }
        guard !seriesBaseKeys.isEmpty else { return nil }

        let rootKey = rootParsed.titleKey
        let rootBase = SeriesFilmRules.baseKey(of: rootKey)
        let isDirectlyVerified = (!rootKey.isEmpty && pageKeys.contains(rootKey))
            || (!rootBase.isEmpty && seriesBaseKeys.contains(rootBase))

        let rootEntries: [NetworkShareEntry]
        if seriesRoot == currentFolder {
            rootEntries = currentFolderEntries
        } else if let listed = await listCached(seriesRoot, listing: listing) {
            rootEntries = listed
        } else {
            return nil
        }
        guard !Task.isCancelled else { return nil }

        if !isDirectlyVerified {
            let siblingEntries = rootEntries.map {
                TitleDetailFolderDiscoverer.DiscoveredEntry(url: $0.url, isDirectory: $0.kind == .folder, name: $0.name)
            }
            guard TitleDetailFolderDiscoverer.isUncontestedSeriesRoot(
                seriesRoot.url,
                siblings: siblingEntries,
                seriesBaseKeys: seriesBaseKeys,
                rootName: trimmedRoot
            ) else {
                return nil
            }
        }
        return (rootParsed, rootEntries, trimmedRoot)
    }

    /// Discovers subfolder units of the series root (the general discovery) and, for the seasons whose folder carries a `split`
    /// decision, those folders as separate groups (`splitSeasonUnits`): the general discovery skips them as seasons.
    func discoverUnits(
        seriesRoot: DriveFolderRef,
        seriesRootName: String,
        seriesRootAncestors: [String],
        seriesTitleKey: String,
        seriesAlternateTitle: String? = nil,
        currentFolder: DriveFolderRef,
        currentFolderEntries: [NetworkShareEntry],
        seriesMedianEpisodeSeconds: Double?,
        listing: any DriveBrowserListing,
        watch: any DriveWatchStateStore,
        splitSeasons: Set<Int> = []
    ) async -> DriveDetailUnitDiscoveryResult {
        var result = await discoverGeneralUnits(
            seriesRoot: seriesRoot, seriesRootName: seriesRootName, seriesRootAncestors: seriesRootAncestors,
            seriesTitleKey: seriesTitleKey, seriesAlternateTitle: seriesAlternateTitle, currentFolder: currentFolder,
            currentFolderEntries: currentFolderEntries, seriesMedianEpisodeSeconds: seriesMedianEpisodeSeconds,
            listing: listing, watch: watch, splitSeasons: splitSeasons)
        guard !splitSeasons.isEmpty, !Task.isCancelled else { return result }
        await discoverSplitSeasonUnits(
            into: &result, splitSeasons: splitSeasons,
            seriesRoot: seriesRoot, seriesRootName: seriesRootName, seriesRootAncestors: seriesRootAncestors,
            seriesTitleKey: seriesTitleKey, seriesAlternateTitle: seriesAlternateTitle, currentFolder: currentFolder,
            currentFolderEntries: currentFolderEntries, listing: listing, watch: watch)
        return result
    }

    /// Lists the sibling season folders whose number is a split season (never the folder the page is open in) and reads each as
    /// season 1 with its watch states. Uses `listIfReady` only, like every other drive discovery.
    private func discoverSplitSeasonUnits(
        into result: inout DriveDetailUnitDiscoveryResult,
        splitSeasons: Set<Int>,
        seriesRoot: DriveFolderRef,
        seriesRootName: String,
        seriesRootAncestors: [String],
        seriesTitleKey: String,
        seriesAlternateTitle: String?,
        currentFolder: DriveFolderRef,
        currentFolderEntries: [NetworkShareEntry],
        listing: any DriveBrowserListing,
        watch: any DriveWatchStateStore
    ) async {
        guard let verified = await verifiedRoot(
            seriesRoot: seriesRoot, seriesRootName: seriesRootName, seriesRootAncestors: seriesRootAncestors,
            seriesTitleKey: seriesTitleKey, seriesAlternateTitle: seriesAlternateTitle, currentFolder: currentFolder,
            currentFolderEntries: currentFolderEntries, listing: listing), !Task.isCancelled else { return }
        struct Pending { var season: Int; var name: String; var url: URL; var videos: [(entry: NetworkShareEntry, stable: MediaSource, folder: DriveFolderRef, parsed: ParsedMediaTitle)] }
        var folders: [(child: NetworkShareEntry, ref: DriveFolderRef, season: Int)] = []
        var seenSeasons = Set<Int>()
        for child in verified.rootEntries.sorted(by: { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) where child.kind == .folder {
            let ref = seriesRoot.child(child)
            guard ref != currentFolder,
                  let number = MediaTitleParser.seasonNumber(ofFolderName: MediaTitleParser.trimFolderName(child.name)),
                  splitSeasons.contains(number), seenSeasons.insert(number).inserted else { continue }
            folders.append((child, ref, number))
        }
        var pending: [Pending] = []
        var watchPaths: [String] = []
        for folder in folders.prefix(Self.maximumSeasonFolders) {
            guard !Task.isCancelled else { return }
            guard let entries = await listCached(folder.ref, listing: listing), !Task.isCancelled else { continue }
            let parents = seriesRootAncestors + [seriesRootName, folder.child.name]
            var videos: [(entry: NetworkShareEntry, stable: MediaSource, folder: DriveFolderRef, parsed: ParsedMediaTitle)] = []
            for entry in entries where entry.kind == .media && DriveItemKind(entry) == .video {
                guard let stable = listing.stableSource(for: entry, in: folder.ref) else { continue }
                videos.append((entry, stable, folder.ref, MediaTitleParser.parse(name: entry.name, isFolder: false, parents: parents)))
                watchPaths.append(DriveFileIdentity.libraryPath(for: stable))
            }
            guard !videos.isEmpty else { continue }
            pending.append(Pending(season: folder.season, name: folder.child.name, url: folder.child.url, videos: videos))
        }
        guard !pending.isEmpty else { return }
        let states = await watch.watchStates(for: Array(Set(watchPaths)))
        guard !Task.isCancelled else { return }
        for unit in pending {
            let files: [TitleDetailFile] = unit.videos.map { item in
                let id = DriveTitleDetailSource.fileID(for: item.stable.url)
                let state = states[DriveFileIdentity.libraryPath(for: item.stable)]
                let resolution: TitleDetailTechnicalFacts.Resolution? = {
                    guard let width = state?.videoWidth, let height = state?.videoHeight, width > 0, height > 0 else { return nil }
                    return .init(width: width, height: height)
                }()
                let ext = (item.entry.name as NSString).pathExtension.lowercased()
                result.entriesByID[id] = item.entry
                if let size = item.entry.size { result.sizesByID[id] = size }
                result.stableSourcesByID[id] = item.stable
                result.foldersByID[id] = item.folder
                return TitleDetailFile(
                    id: id, url: item.stable.url, title: FlayerDisplayText.displayName(item.entry.name),
                    season: 1, seasonEnd: nil, episode: item.parsed.episode, episodeEnd: item.parsed.episodeEnd,
                    episodeTitle: item.parsed.episodeTitle, isSpecial: false,
                    duration: state?.duration ?? 0, resumePosition: state?.position ?? 0,
                    watched: state?.watched ?? false, lastPlayed: state?.lastPlayed,
                    technical: TitleDetailTechnicalFacts(container: ext.isEmpty ? nil : ext, resolution: resolution,
                                                         audioTrackCount: state?.audioTrackCount, subtitleTrackCount: state?.subtitleTrackCount,
                                                         chapterCount: state?.chapterCount),
                    frameThumbnailFile: item.stable.url)
            }.sorted(by: TitleDetailLocal.compareEpisodes)
            result.splitSeasonUnits.append(DriveDetailSplitSeasonUnit(
                seasonNumber: unit.season, folderName: MediaTitleParser.trimFolderName(unit.name), folderURL: unit.url, files: files))
        }
    }

    private func discoverGeneralUnits(
        seriesRoot: DriveFolderRef,
        seriesRootName: String,
        seriesRootAncestors: [String],
        seriesTitleKey: String,
        seriesAlternateTitle: String? = nil,
        currentFolder: DriveFolderRef,
        currentFolderEntries: [NetworkShareEntry],
        seriesMedianEpisodeSeconds: Double?,
        listing: any DriveBrowserListing,
        watch: any DriveWatchStateStore,
        splitSeasons: Set<Int>
    ) async -> DriveDetailUnitDiscoveryResult {
        guard !Task.isCancelled else { return DriveDetailUnitDiscoveryResult() }
        guard let verified = await verifiedRoot(
            seriesRoot: seriesRoot,
            seriesRootName: seriesRootName,
            seriesRootAncestors: seriesRootAncestors,
            seriesTitleKey: seriesTitleKey,
            seriesAlternateTitle: seriesAlternateTitle,
            currentFolder: currentFolder,
            currentFolderEntries: currentFolderEntries,
            listing: listing
        ) else { return DriveDetailUnitDiscoveryResult() }
        let rootParsed = verified.rootParsed
        let rootEntries = verified.rootEntries
        guard !Task.isCancelled else { return DriveDetailUnitDiscoveryResult() }

        // Partition child folders into real unit candidates (sorted and capped at 12, D2.1 / N-b),
        // specials folders (tracked separately so specials alone never trigger unit/season merging, S1-b),
        // and sibling season folders (capped at 12, S1).
        var rawUnitCandidates: [(child: NetworkShareEntry, ref: DriveFolderRef, roleWord: UnitRoleWord?)] = []
        var rawSpecialsCandidates: [(child: NetworkShareEntry, ref: DriveFolderRef, roleWord: UnitRoleWord?)] = []
        var seasonSiblingFolders: [(child: NetworkShareEntry, ref: DriveFolderRef, seasonNumber: Int, isSpecial: Bool)] = []

        for child in rootEntries where child.kind == .folder {
            let trimmedChild = MediaTitleParser.trimFolderName(child.name)
            guard !trimmedChild.isEmpty, !trimmedChild.hasPrefix("."),
                  !SeriesFilmRules.isAncillarySeriesSubfolderName(trimmedChild) else { continue }
            let childRef = seriesRoot.child(child)
            if childRef == currentFolder { continue }

            let roleWord = UnitRoleWord.classify(trimmedChild)
            let isSpecials = roleWord == .specials
            let seasonNum = MediaTitleParser.seasonNumber(ofFolderName: trimmedChild)
            let isUnitCandidate = TitleDetailFolderDiscoverer.isCandidateUnitFolderName(trimmedChild, anchorTitle: rootParsed.title)

            if isUnitCandidate {
                rawUnitCandidates.append((child, childRef, roleWord))
            } else if isSpecials {
                rawSpecialsCandidates.append((child, childRef, roleWord))
            }
            if let seasonNum, !isUnitCandidate, !splitSeasons.contains(seasonNum) {
                seasonSiblingFolders.append((child, childRef, seasonNum, seasonNum == 0 || isSpecials))
            }
        }

        // N-b: sort unit candidates with `localizedStandardCompare` before applying the 12 cap, matching Home.
        let unitCandidateFolders = rawUnitCandidates
            .sorted { $0.child.name.localizedStandardCompare($1.child.name) == .orderedAscending }
            .prefix(Self.maximumUnitFolders)

        // S1 + S1-b: specials folders never count as a unit; if there are no real (`roleWord != .specials`)
        // unit candidates, return immediately without listing specials or sibling season folders (1 `listIfReady` call).
        guard unitCandidateFolders.contains(where: { $0.roleWord != .specials }) else {
            return DriveDetailUnitDiscoveryResult()
        }

        struct RawVideoItem {
            var entry: NetworkShareEntry
            var stable: MediaSource
            var folderRef: DriveFolderRef
            var parsed: ParsedMediaTitle
        }
        struct PendingUnit {
            var key: String
            var folderName: String
            var folderURL: URL
            var isWeakUnit: Bool
            var compositeTitle: String
            var compositeKey: String
            var roleWord: UnitRoleWord?
            var rawVideos: [RawVideoItem]
        }
        struct PendingSeason {
            var seasonNumber: Int
            var isSpecial: Bool
            var rawVideos: [RawVideoItem]
        }

        var pendingUnits: [PendingUnit] = []
        var seenUnitKeys = Set<String>()
        var unitWatchPaths: [String] = []

        for candidate in unitCandidateFolders {
            guard !Task.isCancelled else { return DriveDetailUnitDiscoveryResult() }
            guard let childEntries = await listCached(candidate.ref, listing: listing), !Task.isCancelled else { continue }
            let childParents = seriesRootAncestors + [seriesRootName, candidate.child.name]
            var videos: [RawVideoItem] = []
            for entry in childEntries where entry.kind == .media && DriveItemKind(entry) == .video {
                guard let stable = listing.stableSource(for: entry, in: candidate.ref) else { continue }
                let parsed = MediaTitleParser.parse(name: entry.name, isFolder: false, parents: childParents)
                videos.append(RawVideoItem(entry: entry, stable: stable, folderRef: candidate.ref, parsed: parsed))
                unitWatchPaths.append(DriveFileIdentity.libraryPath(for: stable))
            }
            guard !videos.isEmpty else { continue }
            guard let identity = MediaTitleParser.unitCompositeIdentity(
                enclosingTitle: rootParsed.title,
                enclosingYear: rootParsed.year,
                subfolderName: candidate.child.name
            ) else { continue }
            let unitKey = identity.unitTitle
            guard seenUnitKeys.insert(unitKey).inserted else { continue }
            pendingUnits.append(PendingUnit(
                key: unitKey,
                folderName: identity.unitTitle,
                folderURL: candidate.child.url,
                isWeakUnit: identity.isWeakUnit,
                compositeTitle: identity.compositeTitle,
                compositeKey: identity.compositeKey,
                roleWord: identity.roleWord,
                rawVideos: videos
            ))
        }

        guard !Task.isCancelled, !pendingUnits.isEmpty else { return DriveDetailUnitDiscoveryResult() }

        let unitWatchByPath = unitWatchPaths.isEmpty ? [:] : await watch.watchStates(for: Array(Set(unitWatchPaths)))
        guard !Task.isCancelled else { return DriveDetailUnitDiscoveryResult() }

        var result = DriveDetailUnitDiscoveryResult()

        func makeFile(
            item: RawVideoItem,
            watchByPath: [String: DriveWatchState],
            overrideSeason: Int?,
            isSpecial: Bool,
            isWeakUnit: Bool
        ) -> TitleDetailFile {
            let id = DriveTitleDetailSource.fileID(for: item.stable.url)
            let state = watchByPath[DriveFileIdentity.libraryPath(for: item.stable)]
            let resolution: TitleDetailTechnicalFacts.Resolution? = {
                guard let width = state?.videoWidth, let height = state?.videoHeight, width > 0, height > 0 else { return nil }
                return .init(width: width, height: height)
            }()
            let ext = (item.entry.name as NSString).pathExtension.lowercased()
            let technical = TitleDetailTechnicalFacts(
                container: ext.isEmpty ? nil : ext,
                resolution: resolution,
                audioTrackCount: state?.audioTrackCount,
                subtitleTrackCount: state?.subtitleTrackCount,
                chapterCount: state?.chapterCount
            )
            let ep: Int? = {
                if let e = item.parsed.episode { return e }
                guard isWeakUnit else { return nil }
                let stem = item.entry.url.deletingPathExtension().lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
                guard (1...3).contains(stem.count), stem.allSatisfy({ $0.isASCII && $0.isNumber }), let v = Int(stem), v > 0 else { return nil }
                return v
            }()
            result.entriesByID[id] = item.entry
            if let size = item.entry.size { result.sizesByID[id] = size }
            result.stableSourcesByID[id] = item.stable
            result.foldersByID[id] = item.folderRef
            return TitleDetailFile(
                id: id,
                url: item.stable.url,
                title: FlayerDisplayText.displayName(item.entry.name),
                season: overrideSeason ?? item.parsed.season,
                seasonEnd: item.parsed.seasonEnd,
                episode: ep,
                episodeEnd: item.parsed.episodeEnd,
                episodeTitle: item.parsed.episodeTitle,
                isSpecial: isSpecial || item.parsed.kind == .special,
                fractionalEpisode: item.parsed.fractionalEpisode,
                specialTag: item.parsed.specialTag,
                duration: state?.duration ?? 0,
                resumePosition: state?.position ?? 0,
                watched: state?.watched ?? false,
                lastPlayed: state?.lastPlayed,
                technical: technical,
                frameThumbnailFile: item.stable.url
            )
        }

        for pending in pendingUnits {
            let files = pending.rawVideos.map { item in
                makeFile(
                    item: item,
                    watchByPath: unitWatchByPath,
                    overrideSeason: nil,
                    isSpecial: pending.roleWord == .specials,
                    isWeakUnit: pending.isWeakUnit
                )
            }.sorted(by: TitleDetailLocal.compareEpisodes)
            guard let classification = TitleDetailFolderDiscoverer.classifyUnit(
                files: files,
                isWeakUnit: pending.isWeakUnit,
                seriesMedianEpisodeSeconds: seriesMedianEpisodeSeconds
            ) else { continue }
            if pending.roleWord == .specials, classification != .episodeLike {
                continue
            }
            result.units.append(TitleDetailDiscoveredUnit(
                key: pending.key,
                folderName: pending.folderName,
                folderURL: pending.folderURL,
                isWeakUnit: pending.isWeakUnit,
                compositeTitle: pending.compositeTitle,
                compositeKey: pending.compositeKey,
                anchorTitle: rootParsed.title,
                anchorYear: rootParsed.year,
                roleWord: pending.roleWord,
                files: files,
                classification: classification
            ))
        }

        // S1 + S1-b: specials folders never count as a unit; sibling seasons and specials units are listed
        // and merged ONLY after at least one real (`roleWord != .specials`) unit has been found.
        guard result.units.contains(where: { $0.roleWord != .specials }) else {
            return DriveDetailUnitDiscoveryResult()
        }

        // A3: when a real unit exists, also track specials folders (up to 4, sorted as on Home) for side-story fallback.
        if !rawSpecialsCandidates.isEmpty {
            let sortedSpecials = rawSpecialsCandidates
                .sorted { $0.child.name.localizedStandardCompare($1.child.name) == .orderedAscending }
                .prefix(4)
            var pendingSpecials: [PendingUnit] = []
            var specialsWatchPaths: [String] = []
            for candidate in sortedSpecials {
                guard !Task.isCancelled else { return DriveDetailUnitDiscoveryResult() }
                guard let childEntries = await listCached(candidate.ref, listing: listing), !Task.isCancelled else { continue }
                let childParents = seriesRootAncestors + [seriesRootName, candidate.child.name]
                var videos: [RawVideoItem] = []
                for entry in childEntries where entry.kind == .media && DriveItemKind(entry) == .video {
                    guard let stable = listing.stableSource(for: entry, in: candidate.ref) else { continue }
                    let parsed = MediaTitleParser.parse(name: entry.name, isFolder: false, parents: childParents)
                    videos.append(RawVideoItem(entry: entry, stable: stable, folderRef: candidate.ref, parsed: parsed))
                    specialsWatchPaths.append(DriveFileIdentity.libraryPath(for: stable))
                }
                guard !videos.isEmpty else { continue }
                guard let identity = MediaTitleParser.unitCompositeIdentity(
                    enclosingTitle: rootParsed.title,
                    enclosingYear: rootParsed.year,
                    subfolderName: candidate.child.name
                ) else { continue }
                let unitKey = identity.unitTitle
                guard seenUnitKeys.insert(unitKey).inserted else { continue }
                pendingSpecials.append(PendingUnit(
                    key: unitKey,
                    folderName: identity.unitTitle,
                    folderURL: candidate.child.url,
                    isWeakUnit: identity.isWeakUnit,
                    compositeTitle: identity.compositeTitle,
                    compositeKey: identity.compositeKey,
                    roleWord: identity.roleWord,
                    rawVideos: videos
                ))
            }
            if !pendingSpecials.isEmpty {
                let spWatchByPath = specialsWatchPaths.isEmpty ? [:] : await watch.watchStates(for: Array(Set(specialsWatchPaths)))
                guard !Task.isCancelled else { return DriveDetailUnitDiscoveryResult() }
                for pending in pendingSpecials {
                    let files = pending.rawVideos.map { item in
                        makeFile(
                            item: item,
                            watchByPath: spWatchByPath,
                            overrideSeason: nil,
                            isSpecial: true,
                            isWeakUnit: pending.isWeakUnit
                        )
                    }.sorted(by: TitleDetailLocal.compareEpisodes)
                    guard let classification = TitleDetailFolderDiscoverer.classifyUnit(
                        files: files,
                        isWeakUnit: pending.isWeakUnit,
                        seriesMedianEpisodeSeconds: seriesMedianEpisodeSeconds
                    ), classification == .episodeLike else { continue }
                    result.units.append(TitleDetailDiscoveredUnit(
                        key: pending.key,
                        folderName: pending.folderName,
                        folderURL: pending.folderURL,
                        isWeakUnit: pending.isWeakUnit,
                        compositeTitle: pending.compositeTitle,
                        compositeKey: pending.compositeKey,
                        anchorTitle: rootParsed.title,
                        anchorYear: rootParsed.year,
                        roleWord: pending.roleWord,
                        files: files,
                        classification: classification
                    ))
                }
            }
        }

        let sortedSeasons = seasonSiblingFolders.sorted { left, right in
            if left.seasonNumber != right.seasonNumber { return left.seasonNumber < right.seasonNumber }
            return left.child.name.localizedStandardCompare(right.child.name) == .orderedAscending
        }.prefix(Self.maximumSeasonFolders)

        var pendingSeasons: [PendingSeason] = []
        var seasonWatchPaths: [String] = []
        for sibling in sortedSeasons {
            guard !Task.isCancelled else { return DriveDetailUnitDiscoveryResult() }
            guard let childEntries = await listCached(sibling.ref, listing: listing), !Task.isCancelled else { continue }
            let childParents = seriesRootAncestors + [seriesRootName, sibling.child.name]
            var videos: [RawVideoItem] = []
            for entry in childEntries where entry.kind == .media && DriveItemKind(entry) == .video {
                guard let stable = listing.stableSource(for: entry, in: sibling.ref) else { continue }
                let parsed = MediaTitleParser.parse(name: entry.name, isFolder: false, parents: childParents)
                videos.append(RawVideoItem(entry: entry, stable: stable, folderRef: sibling.ref, parsed: parsed))
                seasonWatchPaths.append(DriveFileIdentity.libraryPath(for: stable))
            }
            guard !videos.isEmpty else { continue }
            pendingSeasons.append(PendingSeason(seasonNumber: sibling.seasonNumber, isSpecial: sibling.isSpecial, rawVideos: videos))
        }

        if !pendingSeasons.isEmpty {
            let seasonWatchByPath = seasonWatchPaths.isEmpty ? [:] : await watch.watchStates(for: Array(Set(seasonWatchPaths)))
            guard !Task.isCancelled else { return DriveDetailUnitDiscoveryResult() }
            for seasonGroup in pendingSeasons {
                for item in seasonGroup.rawVideos {
                    result.extraEpisodes.append(makeFile(
                        item: item,
                        watchByPath: seasonWatchByPath,
                        overrideSeason: seasonGroup.seasonNumber,
                        isSpecial: seasonGroup.isSpecial,
                        isWeakUnit: false
                    ))
                }
            }
        }

        return result
    }

    private func listCached(_ folder: DriveFolderRef, listing: any DriveBrowserListing) async -> [NetworkShareEntry]? {
        guard !Task.isCancelled else { return nil }
        let now = clock()
        let hit: [NetworkShareEntry]? = lock.withLock {
            guard let entry = cache[folder] else { return nil }
            if entry.expiresAt > now { return entry.entries }
            cache.removeValue(forKey: folder)
            return nil
        }
        if let hit { return hit }
        guard let listed = await listing.listIfReady(folder), !Task.isCancelled else { return nil }
        if cacheLifetime > 0 {
            let expiresAt = clock().addingTimeInterval(cacheLifetime)
            lock.withLock {
                if cache.count >= Self.maximumCacheEntries {
                    cache.removeAll(keepingCapacity: true)
                }
                cache[folder] = CacheEntry(entries: listed, expiresAt: expiresAt)
            }
        }
        return listed
    }
}

// MARK: - Texts that differ from a library title (spec 5.2)

enum DriveDetailText {
    /// `1.9 GB · 24 分钟 · 1920 × 1080 · 2 条音轨 · 1 条字幕`: only the parts that are known.
    static func metaLine(size: Int64?, file: TitleDetailFile?) -> String {
        var parts: [String] = []
        if let size, size > 0 { parts.append(FlayerFileFacts.size(size)) }
        if let file {
            if let text = TitleDetailFormat.duration(seconds: file.duration) { parts.append(text) }
            if let text = TitleDetailFormat.resolution(file.technical) { parts.append(text) }
            if let count = file.technical.audioTrackCount, count > 0 { parts.append(count == 1 ? FL("1 条音轨") : FL("\(count) 条音轨")) }
            if let count = file.technical.subtitleTrackCount, count > 0 { parts.append(count == 1 ? FL("1 条字幕") : FL("\(count) 条字幕")) }
        }
        return parts.joined(separator: " · ")
    }

    static let maximumSidecarNames = 3

    /// `同名字幕：a.srt、b.ass`; with more than three, the first three and `等 5 个`. Nil when there are none.
    static func sidecarLine(_ names: [String]) -> String? {
        guard !names.isEmpty else { return nil }
        let safe = names.prefix(maximumSidecarNames).map(FlayerDisplayText.displayName)
        var list = safe.joined(separator: FL("、"))
        if names.count > maximumSidecarNames { list += " " + FL("等 \(names.count) 个") }
        return FL("同名字幕：\(verbatim: list)")
    }

    /// The title of the detail page's third button and the symbol that goes with it.
    static func markButton(watched: Bool) -> (title: String, symbol: String) {
        watched ? (FL("已看完"), "checkmark.circle.fill") : (FL("标记为已看"), "checkmark")
    }

    /// The help of every marking control while the history is off.
    static var historyOffHelp: String { FL("记录播放历史已关闭，无法标记") }

    /// The notice above the card when the drive sent no data for the clicked file.
    static func noDataNotice(driveName: String) -> String {
        FL("网盘没有送来这个文件的数据（等待了 8 秒）。播放可能会失败；请在 \(verbatim: FlayerDisplayText.displayName(driveName)) 中确认文件可以下载。")
    }

    /// Whether the page scrolls the clicked row into view: only when it is not among the first rows (it is on screen already).
    static func scrollsToPinned(index: Int) -> Bool { index >= 4 }
}
