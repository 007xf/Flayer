import Foundation

/// A file-specific sidecar belongs to its file. Folder-wide names are only hints:
/// they must not be broadcast from a mixed folder or a random containing library.
struct CatalogSidecarScope {
    let video: URL
    let root: URL
    let initial: ParsedMediaTitle
    let sidecars: CatalogDisk.Sidecars
    private var decisions: [String: LibraryWallLocalArtState] = [:]
    private static let genericStems = Set(["poster","cover","folder","default","movie","show","tvshow"])
    private static let ancillary = Set(["subs","subtitles","extras","trailers","metadata","artwork","extrafanart","extrathumbs","thumbnails","artwork cache","artwork user","artwork cache titledetails"])
    init(video: URL, root: URL, initial: ParsedMediaTitle, sidecars: CatalogDisk.Sidecars) {
        self.video = video; self.root = root; self.initial = initial; self.sidecars = sidecars
    }
    static func key(_ text: String) -> String {
        text.precomposedStringWithCanonicalMapping.folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .components(separatedBy: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "._-"))).filter { !$0.isEmpty }.joined(separator: " ")
    }
    static func isSeries(_ parsed: ParsedMediaTitle) -> Bool {
        [.episode,.special,.seriesFolder].contains(parsed.kind)
    }
    func specific(_ file: URL) -> Bool {
        guard file.deletingLastPathComponent().path == video.deletingLastPathComponent().path else { return false }
        let basename = file.deletingPathExtension().lastPathComponent, stem = video.deletingPathExtension().lastPathComponent
        return basename == stem + "-poster" ||
               (basename == stem && !Self.genericStems.contains(Self.key(basename)))
    }
    /// The backdrop layout has three additional file-specific stems. Keep poster/NFO ownership unchanged.
    mutating func backdropDecision(_ file: URL) -> LibraryWallLocalArtState {
        if file.deletingLastPathComponent().path == video.deletingLastPathComponent().path {
            let stem = video.deletingPathExtension().lastPathComponent
            let name = file.deletingPathExtension().lastPathComponent
            if ["-landscape", "-thumb", "-fanart"].contains(where: { name == stem + $0 }) { return .found }
            // A film literally named "fanart" must not turn a generic backdrop into file-specific art.
            if specific(file) {
                let directory = file.deletingLastPathComponent()
                if let known = decisions[directory.path] { return known }
                let checked = check(directory, parentOfSeason: false)
                decisions[directory.path] = checked
                return checked
            }
        }
        return decision(file)
    }

    /// Called only for existing generic files. Never lists a real mount to search for art;
    /// each visible card inspects at most two in-scope directory name lists, with a hard cap.
    mutating func decision(_ file: URL) -> LibraryWallLocalArtState {
        if specific(file) { return .found }
        let d = file.deletingLastPathComponent(), current = video.deletingLastPathComponent()
        if let known = decisions[d.path] { return known }
        let result: LibraryWallLocalArtState
        if d.path == current.path {
            result = check(current, parentOfSeason: false)
        } else if Self.isSeries(initial), d.path == LocalArtworkLayout.seriesRoot(video: video).path,
                  MediaTitleParser.seasonNumber(ofFolderName: current.lastPathComponent) != nil {
            let child = decisions[current.path] ?? check(current, parentOfSeason: false)
            decisions[current.path] = child
            if child != .found { result = child }
            else if Self.key(MediaTitleParser.parse(name: d.lastPathComponent, isFolder: true).title) != Self.key(initial.title) {
                result = .unverifiedDirectory
            } else {
                result = check(d, parentOfSeason: true)
            }
        } else { result = .unverifiedDirectory }
        decisions[d.path] = result
        return result
    }
    private func check(_ directory: URL, parentOfSeason: Bool) -> LibraryWallLocalArtState {
        guard let members = sidecars.members(of: directory) else { return .unverifiedDirectory }
        let series = Self.isSeries(initial), wanted = Self.key(initial.title)
        for name in members.folders where !Self.ancillary.contains(Self.key(name)) {
            guard series, MediaTitleParser.seasonNumber(ofFolderName: name) != nil else { return .ambiguousDirectory }
        }
        let leaf = video.lastPathComponent
        if !parentOfSeason && !members.videos.contains(leaf) { return .unverifiedDirectory }
        for name in members.videos where parentOfSeason || name != leaf {
            // Distinct film stems do not share generic art, even if a parser strips their version suffix.
            if !series {
                if (name as NSString).deletingPathExtension == (leaf as NSString).deletingPathExtension { continue }
                return .ambiguousDirectory
            }
            // A different programme must not inherit the directory name and thereby seem identical.
            let explicit = MediaTitleParser.parse(name: name)
            if Self.isSeries(explicit), !explicit.title.isEmpty {
                if !wanted.isEmpty && Self.key(explicit.title) == wanted { continue }
                return .ambiguousDirectory
            }
            // Only a plain numeric episode file inside a confirmed season can inherit a programme name.
            let token = (name as NSString).deletingPathExtension
            if !parentOfSeason, MediaTitleParser.seasonNumber(ofFolderName: directory.lastPathComponent) != nil,
               !token.isEmpty, token.utf8.count <= 3, token.utf8.allSatisfy({ (48...57).contains($0) }) { continue }
            return .ambiguousDirectory
        }
        return .found
    }
}
