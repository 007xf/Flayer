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
    }

    struct Snapshot: Sendable {
        var driveName: String
        var folderNames: [String]
        var entries: [NetworkShareEntry]
        var clicked: NetworkShareEntry
        var stableURLs: [URL: URL]
        var watchStates: [URL: DriveWatchState]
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
                   stableURL: { snapshot.stableURLs[$0.id] }, watch: { snapshot.watchStates[$0.id] }))
    }

    /// The reading of the folder for the page opened on `input.clicked`; nil when that entry is not a media file or has no stable address.
    static func make(_ input: Input) -> Output? {
        let clicked = input.clicked
        guard clicked.kind == .media, input.stableURL(clicked) != nil else { return nil }
        let clickedKind = DriveItemKind(clicked)
        let siblings = input.entries.filter { $0.kind == .media && DriveItemKind($0) == clickedKind }
        let folderName = input.folderNames.last ?? ""
        let parents = Array(input.folderNames.dropLast())
        let folder = MediaTitleParser.parse(name: folderName, isFolder: true, parents: parents)
        var parsed: [URL: ParsedMediaTitle] = [:]
        for entry in siblings { parsed[entry.id] = MediaTitleParser.parse(name: entry.name, isFolder: false, parents: input.folderNames) }
        let clickedParse = parsed[clicked.id] ?? MediaTitleParser.parse(name: clicked.name, isFolder: false, parents: input.folderNames)
        let numbered = siblings.filter { parsed[$0.id]?.episode != nil }

        let kind: TitleDetailKind
        if clickedKind == .video, numbered.count >= 2 { kind = .series }
        else if clickedKind == .video, clickedParse.kind == .movie { kind = .film }
        else { kind = .other }

        let sample = numbered.compactMap({ parsed[$0.id] }).first(where: { !$0.title.isEmpty }) ?? numbered.first.flatMap { parsed[$0.id] }
        let seriesTitle = folder.title.isEmpty ? (sample?.title ?? "") : folder.title
        let year = folder.year ?? sample?.year ?? clickedParse.year
        let rawDisplayTitle: String
        switch kind {
        case .series: rawDisplayTitle = seriesTitle.isEmpty ? DriveItemText.baseName(clicked.name) : seriesTitle
        case .film: rawDisplayTitle = clickedParse.title.isEmpty ? DriveItemText.baseName(clicked.name) : clickedParse.title
        case .other: rawDisplayTitle = DriveItemText.baseName(clicked.name)
        }
        let displayTitle = FlayerDisplayText.displayName(rawDisplayTitle)
        let season = folder.season ?? sample?.season ?? 1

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
                                                      audioTrackCount: state?.audioTrackCount, subtitleTrackCount: state?.subtitleTrackCount)
            let inSeries = kind == .series
            files.append(TitleDetailFile(
                id: id, url: url, title: FlayerDisplayText.displayName(entry.name),
                season: inSeries && info.episode != nil ? (info.season ?? season) : nil, seasonEnd: nil,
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
        if kind != .other, !rawDisplayTitle.isEmpty { titleKey = MediaTitleParser.titleKey(title: rawDisplayTitle, year: year) }
        else {
            let folderURL = clickedURL.deletingLastPathComponent().absoluteString
            titleKey = "drive:" + String(DriveBrowserHash.sha256Hex(folderURL).prefix(16))
        }
        let local = TitleDetailLocal(titleKey: titleKey, displayTitle: displayTitle, year: year, kind: kind, files: files,
                                     pinnedFileID: pinned, isDrive: true)
        let query: DriveLookupQuery? = {
            switch kind {
            case .series:
                var cleaned = folder.title.isEmpty ? (sample ?? ParsedMediaTitle()) : folder
                if cleaned.year == nil { cleaned.year = year }
                return DriveLookupQuery(parsed: cleaned, kind: .series)
            case .film:
                return DriveLookupQuery(parsed: clickedParse, kind: .film)
            case .other:
                return nil
            }
        }()
        let seed = DriveGeneratedLabel.seed(seriesTitle: kind == .other ? nil : displayTitle, folderName: folderName)
        let safeDriveName = input.driveName.isEmpty ? "" : FlayerDisplayText.displayName(input.driveName)
        let safeFolderTitle = folderName.isEmpty ? "" : FlayerDisplayText.displayName(folderName)
        return Output(local: local, driveName: safeDriveName, folderTitle: safeFolderTitle, sizes: sizes, entries: byID,
                      sidecars: sidecars(for: clicked, in: input.entries), query: query, season: kind == .series ? season : nil,
                      posterSeed: seed, posterTitle: kind == .other ? (seed.isEmpty ? displayTitle : FlayerDisplayText.displayName(seed)) : displayTitle)
    }

    // MARK: Pieces

    /// A stable 63-bit FNV-1a of the stable path (memory only: it identifies a file inside the page, never inside the library).
    static func fileID(for stableURL: URL) -> Int64 {
        let path = stableURL.isFileURL ? stableURL.standardizedFileURL.path : stableURL.absoluteString
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in path.utf8 { hash ^= UInt64(byte); hash = hash &* 0x100000001b3 }
        return Int64(bitPattern: hash & 0x7FFF_FFFF_FFFF_FFFF)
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
