import Foundation

/// Reads just one title and its identified files over a separate library connection so page assembly can run off the main actor.
public struct TitleDetailLocalReader: Sendable {
    private let databaseURL: URL
    let fileExists: @Sendable (URL) -> Bool
    private let acceptsRemote: @Sendable (URL) -> Bool

    struct RawRead: Sendable {
        let local: TitleDetailLocal
        let rawFiles: [TitleDetailFile]
        let preferredFileID: Int64?
    }

    public init(databaseURL: URL,
                fileExists: @escaping @Sendable (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) },
                acceptsRemote: @escaping @Sendable (URL) -> Bool = { RemoteDriveRegistry.live.owns($0) }) {
        self.databaseURL = databaseURL
        self.fileExists = fileExists
        self.acceptsRemote = acceptsRemote
    }

    public func read(title: HomeTitle, posterFile: URL?) -> TitleDetailLocal {
        readWithRawFiles(title: title, posterFile: posterFile).local
    }

    func readWithRawFiles(title: HomeTitle, posterFile: URL?) -> RawRead {
        let keys = Set(title.memberKeys + [title.key])
        let suffix = HomeModelBuilder.filmKeySuffix
        // A film can acquire the wall's collision suffix after it has already been identified.
        let searchKeys = keys.union(keys.filter { $0.hasSuffix(suffix) }.map { String($0.dropLast(suffix.count)) })
        let homeIDs = Set(title.mediaIDs)
        let isSeries = title.kind == .series
        let entries = rows(ids: homeIDs.sorted(), keys: searchKeys.sorted())?.compactMap { row -> Entry? in
            guard let entry = Entry(row: row, fileExists: fileExists) else { return nil }
            guard homeIDs.contains(entry.file.id) || (searchKeys.contains(entry.key) && entry.belongsTo(isSeries: isSeries)) else { return nil }
            return accepts(entry.file.url) ? entry : nil
        }
        let files = entries?.map(\.file) ?? title.items.filter { accepts($0.url) }.map { item in
            let parsed = Self.parse(item.url)
            return TitleDetailFile(id: item.id, url: item.url, title: item.title, season: item.season, seasonEnd: parsed.seasonEnd,
                                   episode: item.episode, episodeEnd: parsed.episodeEnd, episodeTitle: parsed.episodeTitle,
                                   isSpecial: parsed.kind == .special,
                                   duration: item.duration, resumePosition: item.resumePosition, watched: item.watched,
                                   lastPlayed: item.lastPlayed, technical: .init(container: Self.text(item.url.pathExtension.lowercased())))
        }
        let kind: TitleDetailKind
        if isSeries {
            kind = .series
        } else {
            let isFilm = entries?.contains { $0.kind == .movie } ?? (title.guess == .film || title.guess == .anime)
            kind = isFilm ? .film : .other
        }
        // The wall tile plays its resume item; the page's Continue follows it when that file is still listed.
        let preferredFileID = files.contains { $0.id == title.resumeItem.id }
            ? title.resumeItem.id
            : (files.first(where: \.isResumable)?.id ?? files.first?.id)
        let local = TitleDetailLocal(titleKey: title.key, displayTitle: title.displayTitle, year: title.year, kind: kind,
                                     posterFile: posterFile, files: files, preferredFileID: preferredFileID,
                                     fileExists: fileExists)
        return RawRead(local: local, rawFiles: files, preferredFileID: preferredFileID)
    }

    private func accepts(_ url: URL) -> Bool {
        if url.isFileURL { return !LibraryItem(url: url).isAudio && fileExists(url) }
        return acceptsRemote(url)
    }

    /// The wall's members, any other locally identified rows with those series keys, and unidentified files
    /// from the same indexed library folders. Folder candidates must still match the parser's local title key.
    private func rows(ids: [Int64], keys: [String]) -> [[String: SQLiteValue]]? {
        guard !ids.isEmpty, !keys.isEmpty,
              let database = try? SQLiteDatabase(path: databaseURL.path, readOnly: true) else { return nil }
        let idParameters = ids.map { _ in "?" }.joined(separator: ", ")
        let keyParameters = keys.map { _ in "?" }.joined(separator: ", ")
        let includesCounts = database.tableExists("media_track_counts")
        let countsFields = includesCounts ? ", t.audio_count, t.subtitle_count" : ""
        let countsJoin = includesCounts ? "LEFT JOIN media_track_counts t ON t.media_id = m.id" : ""
        let includesArtwork = database.tableExists("artwork")
        let artworkFields = includesArtwork ? ", a.user_locked AS artwork_user_locked" : ""
        let artworkJoin = includesArtwork ? "LEFT JOIN artwork a ON a.title_key = i.series_key AND i.series_key != ''" : ""
        return try? database.query("""
            WITH home_files AS (SELECT id, folder_id FROM media WHERE id IN (\(idParameters))),
                 title_files AS (
                    SELECT id FROM home_files
                    UNION SELECT media_id FROM media_identity WHERE series_key IN (\(keyParameters))
                    UNION SELECT candidate.id FROM media candidate
                        WHERE candidate.folder_id IN (SELECT folder_id FROM home_files)
                        AND NOT EXISTS (SELECT 1 FROM media_identity WHERE media_id = candidate.id)
                 )
            SELECT m.*, i.media_id AS identity_id, i.kind AS identity_kind, i.series_key, i.source AS identity_source,
                   i.season, i.season_end, i.episode, i.episode_end\(artworkFields)\(countsFields)
            FROM title_files f JOIN media m ON m.id = f.id
            LEFT JOIN media_identity i ON i.media_id = m.id
            \(artworkJoin)
            \(countsJoin)
            ORDER BY m.last_played DESC, m.id DESC
            """, ids.map(SQLiteValue.integer) + keys.map(SQLiteValue.text))
    }

    private static func parse(_ url: URL) -> ParsedMediaTitle {
        url.isFileURL ? MediaTitleParser.parse(url: url) : MediaTitleParser.parse(path: url.path)
    }

    private static func text(_ value: String?) -> String? {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return value
    }

    private struct Entry {
        let file: TitleDetailFile
        let kind: MediaTitleKind
        let key: String

        func belongsTo(isSeries: Bool) -> Bool {
            switch kind {
            case .episode, .special, .seriesFolder: return isSeries
            case .movie, .homeVideo, .recording: return !isSeries
            case .unknown, .extra: return true
            }
        }

        init?(row: [String: SQLiteValue], fileExists: (URL) -> Bool) {
            guard let id = row["id"]?.intValue, let path = row["path"]?.stringValue else { return nil }
            let url = MediaLibrary.url(fromStored: path)
            let hasIdentity = row["identity_id"]?.intValue != nil
            let parsed = TitleDetailLocalReader.parse(url)
            let storedKey = TitleDetailLocalReader.text(row["series_key"]?.stringValue) ?? ""
            let identitySource = row["identity_source"]?.stringValue ?? IdentitySource.name.rawValue
            let userLocked = (row["artwork_user_locked"]?.intValue ?? 0) != 0
            let useStoredIdentity = hasIdentity && !HomeModelBuilder.shouldHealStoredIdentity(
                storedKey: storedKey, sourceRaw: identitySource, userLocked: userLocked, parsed: parsed)
            kind = useStoredIdentity ? (row["identity_kind"]?.stringValue.flatMap(MediaTitleKind.init(rawValue:)) ?? parsed.kind) : parsed.kind
            key = useStoredIdentity ? (storedKey.isEmpty ? parsed.titleKey : storedKey) : parsed.titleKey
            let width = row["width"]?.intValue ?? 0
            let height = row["height"]?.intValue ?? 0
            let resolution = width > 0 && height > 0
                ? TitleDetailTechnicalFacts.Resolution(width: Int(width), height: Int(height))
                : nil
            let technical = TitleDetailTechnicalFacts(
                container: TitleDetailLocalReader.text(row["container"]?.stringValue) ?? TitleDetailLocalReader.text(url.pathExtension.lowercased()),
                videoCodec: TitleDetailLocalReader.text(row["video_codec"]?.stringValue),
                audioCodec: TitleDetailLocalReader.text(row["audio_codec"]?.stringValue),
                resolution: resolution,
                audioTrackCount: row["audio_count"]?.intValue.flatMap { $0 >= 0 ? Int($0) : nil },
                subtitleTrackCount: row["subtitle_count"]?.intValue.flatMap { $0 >= 0 ? Int($0) : nil })
            let frame = row["thumbnail_path"]?.stringValue.flatMap { path -> URL? in
                guard path.hasPrefix("/") else { return nil }
                let file = URL(fileURLWithPath: path)
                return fileExists(file) ? file : nil
            }
            let lastPlayed = row["last_played"]?.doubleValue.flatMap { seconds -> Date? in
                seconds.isFinite && seconds > 0 ? Date(timeIntervalSince1970: seconds) : nil
            }
            let season = useStoredIdentity ? row["season"]?.intValue.map(Int.init) : parsed.season
            let seasonEnd = useStoredIdentity ? row["season_end"]?.intValue.map(Int.init) : parsed.seasonEnd
            let episode = useStoredIdentity ? row["episode"]?.intValue.map(Int.init) : parsed.episode
            let episodeEnd = useStoredIdentity ? row["episode_end"]?.intValue.map(Int.init) : parsed.episodeEnd
            file = TitleDetailFile(id: id, url: url,
                                   title: TitleDetailLocalReader.text(row["title"]?.stringValue) ?? url.deletingPathExtension().lastPathComponent,
                                   season: season,
                                   seasonEnd: seasonEnd,
                                   episode: episode,
                                   episodeEnd: episodeEnd,
                                   episodeTitle: parsed.episodeTitle,
                                   isSpecial: kind == .special, duration: row["duration"]?.doubleValue ?? 0,
                                   resumePosition: row["resume_position"]?.doubleValue ?? 0, watched: row["watched"]?.boolValue ?? false,
                                   lastPlayed: lastPlayed, technical: technical, frameThumbnailFile: frame)
        }
    }
}
