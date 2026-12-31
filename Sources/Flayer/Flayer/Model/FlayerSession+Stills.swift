import Foundation

extension FlayerSession {
    /// Tests install a counting cache here before first use; the app uses `FlayerThumbnailCache.shared`.
    static let stillThumbnailsSlot = FlayerSessionSlotKey<FlayerThumbnailCache>("stills.thumbnails")

    /// Shares the page's provider clients, database, notice and generation. Merely obtaining
    /// this service does not instantiate the NAS browser or start the cinema's indexing.
    var stills: TitleStillService {
        slots.value(for: FlayerSessionSlotKey<TitleStillService>("stills.service"), orInsert: {
            let library = controller.library
            let driveFrames = DriveFrameCache(directories: library.artworkDirectories)
            let service = TitleStillService(.init(
                store: library.artworkStore,
                client: { [weak self] in self?.home.online?.tmdbClient() },
                history: { [weak self] in self?.stillPreferences.persistHistory ?? false },
                allows: { [weak self] subject in self?.stillAllows(subject) ?? false },
                server: { [weak self] id in self?.stillServer(id) },
                locate: { [weak self] subject, online in
                    guard let self else { return .init() }
                    return await self.stillLocation(subject, online: online)
                },
                localFrame: { [weak self] url in
                    guard let self else { return .unavailable }
                    let item = library.item(for: url)
                    let thumbnails = slots.value(for: Self.stillThumbnailsSlot) ?? .shared
                    return await thumbnails.stillFrameResult(for: url, videoWidth: item?.width, isPassive: self.home.posters.isPassive,
                                                             duration: item?.duration)
                },
                driveFrame: { identity in
                    await Task.detached(priority: .utility) { driveFrames.storedStillResult(for: identity) }.value
                },
                candidates: { [weak self] folder in
                    guard let self else { return [] }
                    return await self.stillCandidates(in: folder)
                },
                loadedBrowser: { [weak self] in
                    guard let self, hasDriveBrowserLoaded else { return nil }
                    return driveBrowser
                },
                variant: { [weak self] subject in
                    guard let self else { return nil }
                    switch subject {
                    case .home(let title): return AnyHashable(stillRevision(title))
                    case .cinema(let title):
                        return title.asHomeTitle().map { AnyHashable(self.stillRevision($0)) }
                    case .drive(let query):
                        let revision = home.posters.lookupRevision(forKeys: [query.titleKey, query.unitKey].compactMap { $0 })
                        guard hasDriveBrowserLoaded, let detail = driveBrowser.detail, detail.binding.query == query else { return AnyHashable(revision) }
                        return AnyHashable(StillDriveVariant(revision: revision, entry: detail.entry))
                    case .server(let id, _): return stillServer(id).map { AnyHashable(ObjectIdentifier($0)) }
                    default: return nil
                    }
                },
                storedMatch: { [weak self] subject in
                    guard let self else { return .unknown }
                    if case .drive(let query) = subject { return await self.stillDriveMatch(query) }
                    return await self.stillLocation(subject, online: true).match
                },
                sidecarProbe: { url in
                    await CatalogArtwork.backdropProbe(for: url, parsed: MediaTitleParser.parse(url: url))
                },
                details: { [weak self] media, id, language, gen, client, check, collectionCheck in
                    guard let self else { throw CancellationError() }
                    return try await self.home.titleDetail.fetchDetailsByID(media: media, providerID: id, language: language,
                        generation: gen, client: client, isAllowed: check, collectionAllowed: collectionCheck)
                },
                allowsStored: { [weak self] in self?.home.titleDetail.allowsStillLookup ?? false }
            ))
            // The rule of the charts' posters holds for their stills too.
            service.chartAllowsTMDBPicture = VodChartsRules.allowsTMDBPicture(in: self)
            return service
        })
    }

    private struct StillDriveVariant: Hashable {
        let revision: UInt64
        let entry: NetworkShareEntry
    }
    private func stillRevision(_ title: HomeTitle) -> UInt64 {
        let keys = [title.key] + title.memberKeys + title.items.map(\.sourceKey)
            + title.onlineFoldedMemberKeys + title.aliasMemberKeys + title.absorbedFoldedKeys
            + title.memberFilms.flatMap { [$0.title.key] + $0.title.memberKeys }
        return home.posters.lookupRevision(forKeys: keys)
    }

    private var stillPreferences: FlayerPreferences { (attachedPreferences ?? .shared).value }
    private var stillDrivePolicy: DrivePicturePolicy {
        DrivePicturePolicy(preferences: stillPreferences, networkMediaOpen: isNetworkMediaOpenOrOpening)
    }
    private var stillDriveLookup: LiveDriveOnlineLookup? {
        hasDriveBrowserLoaded ? driveBrowser.services?.lookup as? LiveDriveOnlineLookup : nil
    }
    private func stillServer(_ id: UUID) -> MediaServerClient? {
        guard hasDriveBrowserLoaded, driveBrowser.selection == .server(id),
              let client = driveBrowser.client, client.account.id == id else { return nil }
        return client
    }

    private func stillAllows(_ subject: TitleStillSubject) -> Bool {
        switch subject {
        case .home: return home.titleDetail.allowsStillLookup
        case .cinema(let title):
            let prefs = stillPreferences
            guard prefs.allowsLocal(.cinema) else { return false }
            if hasCinemaLoaded { return cinema.artwork.allowsLookup(for: title, startingRequest: true) }
            // A stored file row need not open Cinema (its initializer reads the catalogue).
            // Curated VOD/creator owners have no file-shaped TMDB grant here.
            guard !title.entries.contains(where: { $0.vod != nil || $0.creator != nil }) else { return false }
            return CinemaArtworkService.allowsFileLookup(isPassive: FlayerSnapshotMode.isActive,
                recordsHistory: home.posters.observedRecordsHistory,
                enrichment: { prefs.persistHistory && prefs.allowsOnlinePosterMatching && prefs.cinema.onlineEnrichment })
        case .drive: return stillDriveLookup?.allowsStillLookup(stillDrivePolicy) == true
        case .chart: return stillPreferences.vodEnabled && stillPreferences.allowsOnlinePosterMatching
        case .server(let id, _): return stillServer(id) != nil
        }
    }

    private func stillLocation(_ subject: TitleStillSubject, online: Bool) async -> TitleStillService.Location {
        switch subject {
        case .home(let title): return await stillHomeLocation(title, subject: subject, online: online)
        case .cinema(let title):
            if let home = title.asHomeTitle() { return await stillHomeLocation(home, subject: subject, online: online) }
            if title.memberFilms.isEmpty && !title.entries.isEmpty && title.entries.allSatisfy({ $0.vod != nil || $0.creator != nil }) {
                return .init(sidecar: .absent, match: .absent, localFrame: .absent, driveFrame: .absent)
            }
            return .init(sidecar: .unknown, match: .unknown, localFrame: .unknown, driveFrame: .absent)
        case .drive(let q):
            var found = TitleStillService.Location(sidecar: .unknown, match: .unknown, localFrame: .absent, driveFrame: .unknown)
            if hasDriveBrowserLoaded, let folder = driveBrowser.currentFolderRef {
                let matchedEntry: NetworkShareEntry?
                if let detail = driveBrowser.detail, detail.binding.query == q {
                    matchedEntry = detail.entry
                } else {
                    matchedEntry = await stillListedDriveEntry(for: q)
                }
                if !Task.isCancelled, hasDriveBrowserLoaded, driveBrowser.currentFolderRef == folder,
                   let entry = matchedEntry,
                   let stable = driveBrowser.services?.listing.stableSource(for: entry, in: folder) {
                    found.sidecar = stable.url.isFileURL ? .known(stable.url) : .absent
                    found.driveFrame = .known(DriveFileIdentity(entry: entry, stable: stable, source: folder.source))
                }
            }
            if online { found.match = await stillDriveMatch(q) }
            return found
        case .chart(let e):
            guard let path = e.backdropPath, let img = TMDBDetailImage(kind: .backdrop, path: path) else {
                return .init(sidecar: .absent, match: .absent, localFrame: .absent, driveFrame: .absent)
            }
            return .init(sidecar: .absent, match: online ? .known((.movie, String(e.id), img)) : .unknown,
                         localFrame: .absent, driveFrame: .absent)
        case .server:
            return .init(sidecar: .absent, match: .absent, localFrame: .absent, driveFrame: .absent)
        }
    }

    /// The stored match of a drive title; it needs no file of the listing.
    private func stillDriveMatch(_ query: DriveLookupQuery) async -> TitleStillService.SourceLocation<TitleStillService.Match> {
        guard let lookup = stillDriveLookup else { return .unknown }
        guard let match = await lookup.storedStillMatch(for: query, policy: stillDrivePolicy) else { return .absent }
        return .known(match)
    }

    private func stillDriveFolderSnapshot(for targets: [NetworkShareEntry]) -> DriveTitleDetailSource.FolderSnapshot {
        let lookup = driveBrowser.services?.lookup
        let decisions: (@Sendable (String) -> [Int: SeriesUnitDecision])? = lookup.map { lookup in
            { @Sendable key in lookup.unitDecisions(forAnchorKey: key) }
        }
        var stableURLs: [URL: URL] = Dictionary(minimumCapacity: targets.count)
        for entry in targets {
            if let url = driveBrowser.stableURL(of: entry) { stableURLs[entry.id] = url }
        }
        return DriveTitleDetailSource.FolderSnapshot(
            folderNames: driveBrowser.path.dropFirst().map(\.title),
            entries: driveBrowser.files,
            stableURLs: stableURLs,
            unitDecisionsFor: decisions
        )
    }

    private func stillListedDriveEntry(for query: DriveLookupQuery) async -> NetworkShareEntry? {
        let ordered = driveBrowser.files.lazy.filter { $0.kind == .media }.sorted {
            ($0.modified ?? .distantPast, $0.url.absoluteString) > ($1.modified ?? .distantPast, $1.url.absoluteString)
        }
        guard !ordered.isEmpty else { return nil }
        let snapshot = stillDriveFolderSnapshot(for: ordered)
        let queries = await DriveTitleDetailSource.queriesAsync(in: snapshot, for: ordered)
        let matching = ordered.filter { queries[$0.id] == query }
        let folderNames = snapshot.folderNames
        // In a folder of episodes every video carries the series' query, also a film that only lies beside them:
        // prefer an episode of this title, then any episode. Names are parsed only until one is found.
        return await Task.detached(priority: .utility) {
            let title = MediaTitleParser.titleKey(title: query.title, year: nil)
            var episode: NetworkShareEntry?
            for entry in matching {
                guard !Task.isCancelled else { break }
                let parsed = MediaTitleParser.parse(name: entry.name, isFolder: false, parents: folderNames)
                guard parsed.episode != nil else { continue }
                if MediaTitleParser.titleKey(title: parsed.title, year: nil) == title { return entry }
                if episode == nil { episode = entry }
            }
            return episode ?? matching.first
        }.value
    }

    private func stillHomeLocation(_ title: HomeTitle, subject: TitleStillSubject, online: Bool) async -> TitleStillService.Location {
        let detail = home.titleDetail
        guard let part = await detail.stillPartResult(for: title), !Task.isCancelled else {
            return .init(sidecar: .unknown, match: .unknown, localFrame: .unknown, driveFrame: .absent)
        }
        let sidecar: TitleStillService.SourceLocation<URL> = part.videoUnreachable
            ? .unknown : (part.video.isFileURL ? .known(part.video) : .absent)
        let localFrame: TitleStillService.SourceLocation<URL> = part.videoUnreachable
            ? .unknown : (part.video.isFileURL ? .known(part.video) : .absent)
        let match: TitleStillService.SourceLocation<TitleStillService.Match>
        if !online || !stillAllows(subject) {
            match = .unknown
        } else if title.isCollection && part.id == nil {
            match = .absent
        } else if HomeModelBuilder.isNetworkKey(part.key) {
            match = .absent
        } else if controller.library.artworkStore == nil {
            match = .unknown
        } else if let found = detail.storedStillMatch(key: part.key, members: part.members, media: part.media, partID: part.id) {
            match = .known(found)
        } else {
            match = .absent
        }
        return .init(sidecar: sidecar, match: match, localFrame: localFrame, driveFrame: .absent, uncertain: part.uncertain)
    }

    /// Current listing values only; neither the listing service nor the provider is asked to enumerate a folder.
    private func stillCandidates(in folder: DriveFolderRef) async -> [TitleStillService.Candidate] {
        let library = controller.library
        var rows: [TitleStillService.Candidate] = []
        if hasDriveBrowserLoaded, driveBrowser.currentFolderRef == folder {
            // Only videos count towards the sixty.
            let visible = Array(driveBrowser.files.lazy.filter { DriveItemKind($0) == .video }.sorted {
                ($0.modified ?? .distantPast, $0.url.absoluteString) > ($1.modified ?? .distantPast, $1.url.absoluteString)
            }.prefix(60))
            if !visible.isEmpty {
                let snapshot = stillDriveFolderSnapshot(for: visible)
                let queries = await DriveTitleDetailSource.queriesAsync(in: snapshot, for: visible)
                let names = visible.map(\.name), folderNames = snapshot.folderNames
                let numbered = await Task.detached(priority: .utility) {
                    names.map { MediaTitleParser.parse(name: $0, isFolder: false, parents: folderNames).episode != nil }
                }.value
                guard !Task.isCancelled else { return [] }
                // A film beside a series' episodes gets the series' query but is not the series' picture.
                let series = Set(zip(visible, numbered).compactMap { $1 ? queries[$0.id] : nil })
                for (e, isEpisode) in zip(visible, numbered) {
                    guard let stable = snapshot.stableURLs[e.id], let q = queries[e.id] else { continue }
                    rows.append(.init(subject: .drive(q), url: stable, date: e.modified ?? .distantPast,
                                      mayStandForSubject: isEpisode || !series.contains(q)))
                }
            }
        }
        let databaseURL = library.databaseURL, dirs = library.artworkDirectories
        let cinemaEntries = await Task.detached(priority: .utility) {
            // Use the same no-follow open as the library's chapter backfill. Foundation
            // re-spells the OS-owned /private/var alias even after resolvingSymlinksInPath;
            // reject arbitrary directory/leaf symlinks rather than following them for a tile.
            guard let path = try? OrganizerFS.systemSpelling(databaseURL.path),
                  let db = try? SQLiteDatabase(path: path, readOnly: true, createIfMissing: false),
                  let store = try? CinemaStore(database: db, artworkDirectories: dirs) else { return [CinemaEntry]() }
            return (try? store.newestStillEntries(in: folder.url, limit: 60, sourceID: folder.source.driveID)) ?? []
        }.value
        guard !Task.isCancelled else { return [] }
        for e in cinemaEntries {
            guard let u = e.stableURL else { continue }
            let t = CinemaTitle(id: e.identityKey ?? e.id, title: e.title, year: e.year,
                                category: e.episode == nil && e.season == nil ? .movie : .series,
                                genres: [], entries: [e], primaryEntryID: e.id)
            rows.append(.init(subject: .cinema(t), url: u, date: e.addedAt))
        }
        let libraryRows = library.newestStillItems(in: folder.url, limit: 60)
        let identities = library.artworkStore?.identities(mediaIDs: libraryRows.map(\.id)) ?? [:]
        for row in libraryRows where !row.isAudio {
            let p = MediaTitleParser.parse(url: row.url)
            let key = identities[row.id].flatMap { $0.seriesKey.isEmpty ? nil : $0.seriesKey } ?? MediaTitleParser.titleKey(title: p.title, year: p.year)
            let item = HomeItem(id: row.id, url: row.url, title: row.title, season: p.season, episode: p.episode,
                                duration: row.duration, resumePosition: row.resumePosition, watched: row.watched,
                                lastPlayed: row.lastPlayed ?? .distantPast, sourceKey: key)
            let isSeries = p.season != nil || p.episode != nil
            let mapped = home.model.model.allTitles.first { $0.items.contains(where: { $0.id == row.id }) && !$0.isCollection }
            let subject = mapped ?? HomeTitle(key: key, memberKeys: [key], displayTitle: p.title,
                                               kind: isSeries ? .series : .film, guess: isSeries ? .series : .film,
                                               year: p.year, items: [item], resumeItem: item, lastPlayed: item.lastPlayed,
                                               progress: 0, isFinished: row.watched, isUnfinished: item.isResumable,
                                               remainingSeconds: nil, caption: .none, canReveal: row.url.isFileURL)
            rows.append(.init(subject: .home(subject), url: row.url, date: row.dateAdded))
        }
        return rows
    }
}
