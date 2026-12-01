import AppKit
import Combine
import Foundation

// What the detail page of a drive item needs from the drive browser (drive-browser spec 5): the reading of the folder, the facts that differ
// from a library title, and the operations it runs (play, mark, copy, read a picture again, look the title up online). The page's model
// (`TitleDetailModel`) takes one of these in place of a library title; nothing here touches a view.

/// The picture of one file as the page uses it.
struct DriveDetailFrame: Sendable {
    var image: NSImage?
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
}

@MainActor
final class DriveDetailBinding: ObservableObject {
    /// The reading of the folder. It is replaced when the library's state of a file changes (a mark, a position saved by playback).
    @Published private(set) var local: TitleDetailLocal
    let driveName: String
    let folderTitle: String
    /// The names of the subtitle files that share the clicked video's name.
    private(set) var sidecars: [String]
    private(set) var posterSeed: String
    private(set) var posterTitle: String
    private(set) var sizes: [Int64: Int64]
    private(set) var entries: [Int64: NetworkShareEntry]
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
    let setWatched: (TitleDetailFile, Bool) -> Void
    let copyName: (TitleDetailFile) -> Void
    let readAgain: (TitleDetailFile) -> Void

    init(output: DriveTitleDetailSource.Output, historyOn: @escaping () -> Bool,
         lookup: @escaping () async -> DriveDetailLookup = { DriveDetailLookup() },
         lookupImage: @escaping (DriveArtworkRef) async -> NSImage? = { _ in nil },
         frame: @escaping (TitleDetailFile) async -> DriveDetailFrame = { _ in DriveDetailFrame() },
         rowPicture: @escaping (TitleDetailFile, Int) -> DriveTilePicture? = { _, _ in nil },
         play: @escaping (TitleDetailFile, Bool) -> Void = { _, _ in },
         setWatched: @escaping (TitleDetailFile, Bool) -> Void = { _, _ in },
         copyName: @escaping (TitleDetailFile) -> Void = { _ in },
         readAgain: @escaping (TitleDetailFile) -> Void = { _ in }) {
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
        self.setWatched = setWatched; self.copyName = copyName; self.readAgain = readAgain
    }

    /// A new reading of the same folder (after a mark or async large-folder build): the page's files keep their ids, so the page stays where it is.
    func update(_ output: DriveTitleDetailSource.Output) {
        let lookupChanged = (output.query != query) || (output.season != season)
        let entriesChanged = output.entries.count != entries.count || output.sizes != sizes || output.sidecars != sidecars
        guard output.local != local || lookupChanged || entriesChanged else { return }
        sizes = output.sizes
        entries = output.entries
        sidecars = output.sidecars
        posterSeed = output.posterSeed
        posterTitle = output.posterTitle
        query = output.query
        season = output.season
        canLookUp = output.query != nil
        local = output.local
    }

    func entry(withID id: Int64) -> NetworkShareEntry? { entries[id] }

    func file(withID id: Int64) -> TitleDetailFile? { local.files.first { $0.id == id } }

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
