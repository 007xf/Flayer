import AppKit
import Combine
import Foundation

// What the detail page of a drive item needs from the drive browser (drive-browser spec 5): the reading of the folder, the facts that differ
// from a library title, and the operations it runs (play, mark, copy, read a picture again, look the title up online). The page's model
// (`TitleDetailModel`) takes one of these in place of a library title; nothing here touches a view.

/// The picture of one file as the page uses it.
struct DriveDetailFrame: Sendable {
    var image: NSImage?
    /// Where the picture is from: it need not be a frame of the file. nil: not known.
    var kind: DrivePictureKind?
    /// The drive sent headers and no data for this file (spec 3.4, 5.3).
    var noData = false
}

/// What the online lookup gave the page: the overview state, the episode titles by season, and the pictures (or refs to fetch progressively).
struct DriveDetailLookup {
    var enrichment: TitleDetailEnrichment<TMDBTitleDetails>?
    var seasons: [Int: TMDBSeasonDetails] = [:]
    var poster: NSImage?
    var backdrop: NSImage?
    var images: [TMDBDetailImage: NSImage] = [:]
    /// Artwork refs fetched progressively after overview and episode titles are already shown.
    var posterRef: DriveArtworkRef?
    var backdropRef: DriveArtworkRef?
    var provider: String?
    /// Provider ID of the matched anchor title (for S3 series unit resolution & movie candidates).
    var providerID: String?
}

@MainActor
final class DriveDetailBinding: ObservableObject {
    /// The reading of the folder. It is replaced when the library's state of a file changes (a mark, a position saved by playback).
    @Published private(set) var local: TitleDetailLocal
    /// Increments whenever local watch states change (after mark/unmark or library notifications) so `TitleDetailModel`
    /// re-reads discovered unit/sibling watch states from the local store without listing the drive again (S2).
    @Published private(set) var watchRefreshRevision = 0
    let driveName: String
    let folderTitle: String
    /// The names of the subtitle files that share the clicked video's name.
    private(set) var sidecars: [String]
    private(set) var posterSeed: String
    private(set) var posterTitle: String
    private(set) var sizes: [Int64: Int64]
    private(set) var entries: [Int64: NetworkShareEntry]
    private var discoveredSizes: [Int64: Int64] = [:]
    private var discoveredEntries: [Int64: NetworkShareEntry] = [:]
    private var discoveredStableSources: [Int64: MediaSource] = [:]
    private var discoveredFiles: [Int64: TitleDetailFile] = [:]
    private(set) var query: DriveLookupQuery?
    private(set) var season: Int?
    /// Whether the page asks the online lookup at all (the folder is recognised as a series or a film).
    private(set) var canLookUp: Bool
    let historyOn: () -> Bool
    let lookup: () async -> DriveDetailLookup
    /// Progressive artwork loader for matched poster, backdrop and cast portraits after overview arrives.
    let lookupImage: (DriveArtworkRef) async -> NSImage?
    let frame: (TitleDetailFile) async -> DriveDetailFrame
    /// Per-row picture model (250 ms stay-visible rule, shared 60-request gate, cancel and drop decoded image on disappear).
    let rowPicture: (TitleDetailFile, Int) -> DriveTilePicture?
    let play: (TitleDetailFile, _ fromStart: Bool) -> Void
    /// Plays `file` with an explicit ordered group queue when playing a discovered unit or sibling-season row (S2).
    let playQueue: (TitleDetailFile, _ queue: [TitleDetailFile]?, _ fromStart: Bool) -> Void
    let setWatched: (TitleDetailFile, Bool) -> Void
    let copyName: (TitleDetailFile) -> Void
    let readAgain: (TitleDetailFile) -> Void
    /// Reads watch states for discovered unit/sibling files strictly from the local store (zero drive listings, S2).
    let readWatchStates: ([String]) async -> [String: DriveWatchState]
    // S3: Drive series detail unit discovery & resolution closures (no-op defaults keep existing tests unchanged).
    let allowsOnlineLookup: () -> Bool
    let discoverUnits: () async -> DriveDetailUnitDiscoveryResult
    let loadUnitOfflineState: ([TitleDetailDiscoveredUnit], String) async -> DriveUnitOfflineState
    let persistKnownUnitRoles: ([OnlineMatchCacheRecord]) async -> Bool
    let seriesMovieCandidates: (String, [String], Int?, PosterContentFacts?) async -> [TMDBMovieCandidate]
    let resolveUnitsOnline: (SeriesUnitResolver.OfflineResolutionOutput, SeriesUnitResolver.AnchorContext, [TMDBMovieCandidate], [String: TMDBTitleDetails], [BangumiRelatedSubject]?, UnitResolutionBudget) async -> SeriesUnitResolver.OnlineResolutionOutput
    let relatedTVDetails: (String) async -> TMDBTitleDetails?
    let relatedTVSeason: (String, Int, String?) async -> TMDBSeasonDetails?
    let movieDetails: (String) async -> TMDBTitleDetails?

    init(output: DriveTitleDetailSource.Output, historyOn: @escaping () -> Bool,
         lookup: @escaping () async -> DriveDetailLookup = { DriveDetailLookup() },
         lookupImage: @escaping (DriveArtworkRef) async -> NSImage? = { _ in nil },
         frame: @escaping (TitleDetailFile) async -> DriveDetailFrame = { _ in DriveDetailFrame() },
         rowPicture: @escaping (TitleDetailFile, Int) -> DriveTilePicture? = { _, _ in nil },
         play: @escaping (TitleDetailFile, Bool) -> Void = { _, _ in },
         playQueue: ((TitleDetailFile, [TitleDetailFile]?, Bool) -> Void)? = nil,
         setWatched: @escaping (TitleDetailFile, Bool) -> Void = { _, _ in },
         copyName: @escaping (TitleDetailFile) -> Void = { _ in },
         readAgain: @escaping (TitleDetailFile) -> Void = { _ in },
         readWatchStates: @escaping ([String]) async -> [String: DriveWatchState] = { _ in [:] },
         allowsOnlineLookup: @escaping () -> Bool = { false },
         discoverUnits: @escaping () async -> DriveDetailUnitDiscoveryResult = { DriveDetailUnitDiscoveryResult() },
         loadUnitOfflineState: @escaping ([TitleDetailDiscoveredUnit], String) async -> DriveUnitOfflineState = { _, _ in DriveUnitOfflineState() },
         persistKnownUnitRoles: @escaping ([OnlineMatchCacheRecord]) async -> Bool = { _ in false },
         seriesMovieCandidates: @escaping (String, [String], Int?, PosterContentFacts?) async -> [TMDBMovieCandidate] = { _, _, _, _ in [] },
         resolveUnitsOnline: @escaping (SeriesUnitResolver.OfflineResolutionOutput, SeriesUnitResolver.AnchorContext, [TMDBMovieCandidate], [String: TMDBTitleDetails], [BangumiRelatedSubject]?, UnitResolutionBudget) async -> SeriesUnitResolver.OnlineResolutionOutput = { _, _, _, _, _, _ in SeriesUnitResolver.OnlineResolutionOutput() },
         relatedTVDetails: @escaping (String) async -> TMDBTitleDetails? = { _ in nil },
         relatedTVSeason: @escaping (String, Int, String?) async -> TMDBSeasonDetails? = { _, _, _ in nil },
         movieDetails: @escaping (String) async -> TMDBTitleDetails? = { _ in nil }) {
        local = output.local
        driveName = output.driveName
        folderTitle = output.folderTitle
        sidecars = output.sidecars
        posterSeed = output.posterSeed
        posterTitle = output.posterTitle
        sizes = output.sizes
        entries = output.entries
        query = output.query
        season = output.season
        canLookUp = output.query != nil
        self.historyOn = historyOn
        self.lookup = lookup; self.lookupImage = lookupImage; self.frame = frame; self.rowPicture = rowPicture; self.play = play
        self.playQueue = playQueue ?? { file, _, fromStart in play(file, fromStart) }
        self.setWatched = setWatched; self.copyName = copyName; self.readAgain = readAgain
        self.readWatchStates = readWatchStates
        self.allowsOnlineLookup = allowsOnlineLookup
        self.discoverUnits = discoverUnits
        self.loadUnitOfflineState = loadUnitOfflineState
        self.persistKnownUnitRoles = persistKnownUnitRoles
        self.seriesMovieCandidates = seriesMovieCandidates
        self.resolveUnitsOnline = resolveUnitsOnline
        self.relatedTVDetails = relatedTVDetails
        self.relatedTVSeason = relatedTVSeason
        self.movieDetails = movieDetails
    }

    /// Merges entries, sizes, stable sources, and discovered files from sibling season/unit folders so playback,
    /// marking, and facts work on unit rows and survive `update(_:)` refreshes (S2, S3).
    func mergeDiscoveredEntries(_ result: DriveDetailUnitDiscoveryResult) {
        for (id, entry) in result.entriesByID {
            discoveredEntries[id] = entry
            if entries[id] == nil { entries[id] = entry }
        }
        for (id, size) in result.sizesByID {
            discoveredSizes[id] = size
            if sizes[id] == nil { sizes[id] = size }
        }
        for (id, source) in result.stableSourcesByID {
            discoveredStableSources[id] = source
        }
        for unit in result.units {
            for file in unit.files { discoveredFiles[file.id] = file }
        }
        for file in result.extraEpisodes {
            discoveredFiles[file.id] = file
        }
        for unit in result.splitSeasonUnits {
            for file in unit.files { discoveredFiles[file.id] = file }
        }
    }

    /// Updates the stored discovered file snapshots after watch states are re-read from the local store (S2).
    func updateDiscoveredFiles(_ files: [TitleDetailFile]) {
        for file in files {
            discoveredFiles[file.id] = file
        }
    }

    /// Signals `TitleDetailModel` to re-read discovered files' watch states from the local store (S2).
    func notifyWatchStatesChanged() {
        watchRefreshRevision &+= 1
    }

    /// A new reading of the same folder (after a mark or async large-folder build): the page's files keep their ids, so the page stays where it is.
    func update(_ output: DriveTitleDetailSource.Output) {
        var mergedSizes = output.sizes
        for (id, size) in discoveredSizes where mergedSizes[id] == nil { mergedSizes[id] = size }
        var mergedEntries = output.entries
        for (id, entry) in discoveredEntries where mergedEntries[id] == nil { mergedEntries[id] = entry }
        let lookupChanged = (output.query != query) || (output.season != season)
        let entriesChanged = mergedEntries.count != entries.count || mergedSizes != sizes || output.sidecars != sidecars
        guard output.local != local || lookupChanged || entriesChanged else { return }
        sizes = mergedSizes
        entries = mergedEntries
        sidecars = output.sidecars
        posterSeed = output.posterSeed
        posterTitle = output.posterTitle
        query = output.query
        season = output.season
        canLookUp = output.query != nil
        local = output.local
    }

    func entry(withID id: Int64) -> NetworkShareEntry? { entries[id] ?? discoveredEntries[id] }

    func stableSource(withID id: Int64) -> MediaSource? { discoveredStableSources[id] }

    func file(withID id: Int64) -> TitleDetailFile? { local.files.first { $0.id == id } ?? discoveredFiles[id] }

    /// A row's marking entry (the menu, the accessibility action): marks or unmarks that file.
    func mark(fileID: Int64, watched: Bool) {
        guard historyOn(), let file = file(withID: fileID) else { return }
        setWatched(file, watched)
    }

    func copyFileName(fileID: Int64) {
        if let file = file(withID: fileID) { copyName(file) }
    }

    var pinnedFile: TitleDetailFile? { local.files.first { $0.id == local.pinnedFileID } }

    /// The size of the clicked file in bytes, when the listing said.
    var pinnedSize: Int64? { local.pinnedFileID.flatMap { sizes[$0] } }

    /// The meta line of the card: size, duration, resolution and track counts of the clicked file, as far as they are known.
    var metaLine: String { DriveDetailText.metaLine(size: pinnedSize, file: pinnedFile) }

    /// Listing facts for a drive detail episode row's second line: size, duration, resolution and modified date when known.
    func episodeFacts(for fileID: Int64) -> String? {
        var parts: [String] = []
        if let size = sizes[fileID], size > 0 { parts.append(FlayerFileFacts.size(size)) }
        if let file = file(withID: fileID) {
            if let duration = TitleDetailFormat.duration(seconds: file.duration) { parts.append(duration) }
            if let resolution = TitleDetailFormat.resolution(file.technical) { parts.append(resolution) }
        }
        if let modified = entries[fileID]?.modified {
            parts.append(FL("修改于 \(verbatim: DriveItemText.modifiedText(modified))"))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var sidecarLine: String? { DriveDetailText.sidecarLine(sidecars) }

    /// The generated poster of the page (2:3), drawn in code from the series (else the folder) name.
    var generatedPoster: NSImage? {
        let content = GeneratedPosterContent(title: posterTitle, seed: posterSeed)
        guard let image = GeneratedPosterRenderer.render(content, width: 360) else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }
}
