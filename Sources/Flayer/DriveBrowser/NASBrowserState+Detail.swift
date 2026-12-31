import AppKit
import Foundation

// The detail page level of the drive browser (drive-browser spec 1.1 D2, 5): the state it adds to `NASBrowserState` and the operations the
// page runs through the seam. The page itself is `DriveDetailScreen`; its model is `TitleDetailModel(drive:)`.

/// The detail page of one video of the open folder. The page is a level of the browser's own stack: back returns to the folder, whose listing
/// (and scroll position, selection of the grid) stays as it was.
struct DriveDetailLevel: Equatable {
    let entry: NetworkShareEntry
    let binding: DriveDetailBinding

    static func == (left: Self, right: Self) -> Bool { left.entry == right.entry && left.binding === right.binding }
}

extension NASBrowserState {
    /// Opens the detail page of `entry` (a plain click on a video, 查看详情, the VoiceOver action). Nothing happens for an entry the page cannot be
    /// made for (a folder, a subtitle file, a source without stable addresses).
    /// Large folders build a cheap clicked-only reading synchronously (so double-click arming works immediately) and fill siblings off-main.
    func showDetail(_ requested: NetworkShareEntry) {
        disarmDoubleClick()
        // Menu and accessibility callbacks may outlive a successful folder refresh.
        // Use the current entry, and never reopen a removed or reclassified row.
        guard DriveItemKind(requested).isMedia, let entry = listedEntry(for: requested.id),
              DriveItemKind(entry).isMedia, detail?.entry != entry else { return }
        let isLarge = DriveEntryArranger.isLarge(files.count) && !FlayerSnapshotMode.isActive
        guard let level = makeDetailLevel(for: entry, initialOnly: isLarge) else { return }
        clearSelection()
        detailRefreshTask?.cancel(); detailRefreshTask = nil; detailRefreshSequence &+= 1
        detail = level
        if isLarge { refreshDetail() }
    }

    /// Back to the folder.
    func closeDetail() {
        disarmDoubleClick()
        detailRefreshTask?.cancel(); detailRefreshTask = nil; detailRefreshSequence &+= 1
        detail = nil
        syncRememberedFailureFootnote()
    }

    /// A binding keeps its clicked entry and its own row models. Rebuild it only when the
    /// selected file or one of the files it displays changed, not for an unrelated listing edit.
    func reconcileDetailAfterListingChange(from previous: [NetworkShareEntry]) {
        guard let level = detail else { return }
        guard let entry = listedEntry(for: level.entry.id), DriveItemKind(entry).isMedia else {
            disarmDoubleClick()
            detail = nil
            return
        }
        if entry == level.entry {
            let priorIDs = Set(previous.map(\.id))
            let needsNewRows = level.binding.entries.values.contains { row in
                priorIDs.contains(row.id) && listedEntry(for: row.id) != row
            }
            if !needsNewRows { return }
        }
        disarmDoubleClick()
        let large = DriveEntryArranger.isLarge(files.count) && !FlayerSnapshotMode.isActive
        detail = makeDetailLevel(for: entry, initialOnly: large)
        if large, detail != nil { refreshDetail() }
    }

    /// A new reading of the folder for the open page (the library's state of a file changed): the page keeps its place.
    /// Large folders build their reading off the main actor and drop out-of-order results via `detailRefreshSequence`.
    func refreshDetail() {
        guard let level = detail else { return }
        detailRefreshSequence &+= 1
        let sequence = detailRefreshSequence
        detailRefreshTask?.cancel()
        if DriveEntryArranger.isLarge(files.count), let snapshot = detailSnapshot(for: level.entry) {
            let generation = navigationGeneration
            let entry = level.entry
            detailRefreshTask = Task { [weak self] in
                guard let output = await DriveTitleDetailSource.makeAsync(snapshot) else { return }
                guard let self, !Task.isCancelled, self.navigationGeneration == generation,
                      self.detailRefreshSequence == sequence, self.detail?.entry == entry,
                      self.detail?.binding === level.binding else { return }
                self.detailRefreshTask = nil
                self.detail?.binding.update(output)
            }
            return
        }
        guard let output = detailOutput(for: level.entry) else { return }
        level.binding.update(output)
    }

    /// Offscreen snapshots only: opens the page and hands back its binding, so that a fixture can be built from its reading.
    func showDetailForSnapshot(_ entry: NetworkShareEntry) -> DriveDetailBinding? {
        showDetail(entry)
        return detail?.binding
    }

    func detailSnapshot(for entry: NetworkShareEntry) -> DriveTitleDetailSource.Snapshot? {
        guard currentFolderRef != nil else { return nil }
        var stableURLs: [URL: URL] = Dictionary(minimumCapacity: files.count)
        var states: [URL: DriveWatchState] = [:]
        for item in files where item.kind == .media {
            if let url = stableURL(of: item) { stableURLs[item.id] = url }
            if let state = watchState(of: item) { states[item.id] = state }
        }
        return DriveTitleDetailSource.Snapshot(driveName: path.first?.title ?? "", folderNames: path.dropFirst().map(\.title),
                                               entries: files, clicked: entry, stableURLs: stableURLs, watchStates: states,
                                               unitDecisionsFor: unitDecisionsReader())
    }

    func detailOutput(for entry: NetworkShareEntry, entries subset: [NetworkShareEntry]? = nil) -> DriveTitleDetailSource.Output? {
        guard currentFolderRef != nil else { return nil }
        let input = DriveTitleDetailSource.Input(
            driveName: path.first?.title ?? "", folderNames: path.dropFirst().map(\.title), entries: subset ?? files, clicked: entry,
            stableURL: { [self] in stableURL(of: $0) },
            watch: { [self] in watchState(of: $0) },
            unitDecisionsFor: unitDecisionsReader())
        return DriveTitleDetailSource.make(input)
    }

    /// The lookup of a series' unit decisions in the shared store (070 decision 1). A plain read: it works while the history is off
    /// (it reads what was decided, writes nothing) and makes no request.
    private func unitDecisionsReader() -> (@Sendable (String) -> [Int: SeriesUnitDecision])? {
        guard let lookup = services?.lookup else { return nil }
        return { anchorKey in lookup.unitDecisions(forAnchorKey: anchorKey) }
    }

    /// Walks up from `currentFolderRef` past season/specials/transparent quality folders to locate the enclosing
    /// drive series root folder crumb (S3), returning nil when the folder has no verified series root.
    private func driveSeriesRootContext(currentFolder: DriveFolderRef) -> (root: DriveFolderRef, name: String, ancestors: [String])? {
        // `path[0]` is the drive/share/volume root; `path[1...]` are real folder names.
        // N-c: the walk-up may pass any number of season, specials, and quality folders;
        // `DriveDetailUnitDiscoverer.discoverUnits` guards the resulting root with the
        // series title/base key or `isUncontestedSeriesRoot` check before listing subfolders.
        guard path.count >= 2 else { return nil }
        var idx = path.count - 1
        while idx >= 2 {
            let trimmed = MediaTitleParser.trimFolderName(path[idx].title)
            let isSeasonOrSpecial = MediaTitleParser.seasonNumber(ofFolderName: trimmed) != nil
                || UnitRoleWord.classify(trimmed) == .specials
            let isTransparentQuality = MediaTitleParser.isQualityOrReleaseOnlyFolder(trimmed)
            if isSeasonOrSpecial || isTransparentQuality {
                idx -= 1
                continue
            }
            break
        }
        guard idx >= 1, let rootRef = folderRef(for: path[idx]) else { return nil }
        let name = path[idx].title
        let ancestors = idx > 1 ? path[1..<idx].map(\.title) : []
        return (rootRef, name, ancestors)
    }

    func makeDetailLevel(for entry: NetworkShareEntry, initialOnly: Bool = false) -> DriveDetailLevel? {
        final class BindingRef { weak var value: DriveDetailBinding? }
        let initialEntries: [NetworkShareEntry]? = initialOnly ? [entry] + files.filter { $0.kind == .subtitle } : nil
        guard let services, let folder = currentFolderRef, let output = detailOutput(for: entry, entries: initialEntries) else { return nil }
        let bindingRef = BindingRef()
        // A split season's own page reads exactly its folder: no walk up to the series root, no sibling listing.
        let seriesRootContext = (output.local.kind == .series && output.local.splitUnitScope == nil)
            ? driveSeriesRootContext(currentFolder: folder) : nil
        let splitSeasons = Set(output.local.unitDecisionsBySeason.filter { $0.value.isSplit }.keys)
        let currentEntriesSnapshot = files
        let discoverer = detailUnitDiscoverer
        let binding = DriveDetailBinding(
            output: output, historyOn: { [weak self] in self?.recordsHistory() ?? false },
            lookup: { [weak self, bindingRef] in
                guard let self, let own = bindingRef.value else { return DriveDetailLookup() }
                return await self.lookupDetail(query: own.query, season: own.season, isSeries: own.local.kind == .series)
            },
            lookupImage: { [weak self] ref in await self?.fetchLookupImage(ref) },
            frame: { [weak self, bindingRef] file in
                guard let self, let own = bindingRef.value else { return DriveDetailFrame() }
                return await self.detailFrame(of: file, entry: own.entry(withID: file.id), folder: folder, query: own.query)
            },
            rowPicture: { [weak self, bindingRef] file, order in
                guard let self, let own = bindingRef.value, let rowEntry = own.entry(withID: file.id) else { return nil }
                return self.makeDetailRowPicture(for: rowEntry, file: file, folder: folder, query: own.query, order: order)
            },
            play: { [weak self, bindingRef] file, fromStart in
                guard let self, let entry = bindingRef.value?.entry(withID: file.id) else { return }
                let queue = self.files.contains(where: { $0.id == entry.id }) ? self.preferredVisibleEntries() : [entry]
                self.playQueue(entry, queue: queue, fromStart: fromStart)
            },
            playQueue: { [weak self, bindingRef] file, queueFiles, fromStart in
                guard let self, let own = bindingRef.value, let entry = own.entry(withID: file.id) else { return }
                let queueEntries: [NetworkShareEntry]
                if let queueFiles, !queueFiles.isEmpty {
                    let mapped = queueFiles.compactMap { own.entry(withID: $0.id) }
                    queueEntries = mapped.isEmpty ? [entry] : mapped
                } else {
                    queueEntries = self.files.contains(where: { $0.id == entry.id }) ? self.preferredVisibleEntries() : [entry]
                }
                self.playQueue(entry, queue: queueEntries, fromStart: fromStart)
            },
            setWatched: { [weak self, bindingRef] file, watched in
                guard let self else { return }
                guard let own = bindingRef.value, let entry = own.entry(withID: file.id) else {
                    self.onMarkRefused?()
                    return
                }
                self.markDetailEntry(entry, in: folder, stableSource: own.stableSource(withID: file.id), watched: watched)
            },
            copyName: { [bindingRef] file in
                let raw = bindingRef.value?.entry(withID: file.id)?.name ?? file.title
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(raw, forType: .string)
            },
            readAgain: { [weak self, bindingRef] file in
                // A disappearing detail can still dispatch an action for a retired URL/key.
                guard let self, let owner = bindingRef.value, self.detail?.binding === owner,
                      let entry = owner.entry(withID: file.id),
                      let identity = services.listing.identity(for: entry, in: folder) else { return }
                services.pictures.readAgain([identity])
                self.resetTilePictureAfterReadAgain(for: entry.id)
            },
            readWatchStates: { paths in
                guard !paths.isEmpty else { return [:] }
                return await services.watch.watchStates(for: paths)
            },
            allowsOnlineLookup: { [weak self] in
                self?.lookupPolicy().allowsOnlineLookup ?? false
            },
            discoverUnits: { [bindingRef] in
                guard let ctx = seriesRootContext, !Task.isCancelled else { return DriveDetailUnitDiscoveryResult() }
                let (localFiles, seriesTitleKey, seriesAltTitle) = await MainActor.run {
                    let own = bindingRef.value
                    return (own?.local.files ?? [], own?.local.titleKey ?? "", own?.query?.alternateTitle)
                }
                let median = SeriesFilmMatcher.medianEpisodeDuration(files: localFiles, tmdbRuntimeMinutes: nil)
                return await discoverer.discoverUnits(
                    seriesRoot: ctx.root,
                    seriesRootName: ctx.name,
                    seriesRootAncestors: ctx.ancestors,
                    seriesTitleKey: seriesTitleKey,
                    seriesAlternateTitle: seriesAltTitle,
                    currentFolder: folder,
                    currentFolderEntries: currentEntriesSnapshot,
                    seriesMedianEpisodeSeconds: median,
                    listing: services.listing,
                    watch: services.watch,
                    splitSeasons: splitSeasons
                )
            },
            loadUnitOfflineState: { units, anchorKey in
                await services.lookup.loadUnitOfflineState(for: units, anchorKey: anchorKey)
            },
            persistKnownUnitRoles: { [weak self] records in
                guard let self else { return false }
                let policy = self.lookupPolicy()
                return await services.lookup.persistKnownUnitRoles(records, policy: policy)
            },
            seriesMovieCandidates: { [weak self] tmdbID, seriesTitles, seriesYear, seriesFacts in
                guard let self else { return [] }
                let policy = self.lookupPolicy()
                return await services.lookup.seriesMovieCandidates(
                    forAnchorTMDBID: tmdbID,
                    seriesTitles: seriesTitles,
                    seriesYear: seriesYear,
                    seriesFacts: seriesFacts,
                    policy: policy
                )
            },
            resolveUnitsOnline: { [weak self] offline, anchor, movieCandidates, movieDetails, preloadedRelations, budget in
                guard let self else { return SeriesUnitResolver.OnlineResolutionOutput() }
                let policy = self.lookupPolicy()
                return await services.lookup.resolveUnitsOnline(
                    offline: offline,
                    anchor: anchor,
                    movieCandidates: movieCandidates,
                    movieDetails: movieDetails,
                    preloadedBangumiRelations: preloadedRelations,
                    budget: budget,
                    policy: policy
                )
            },
            relatedTVDetails: { [weak self] tvID in
                guard let self else { return nil }
                return await services.lookup.relatedTVDetails(tvID: tvID, policy: self.lookupPolicy())
            },
            relatedTVSeason: { [weak self] tvID, seasonNumber, originalLanguage in
                guard let self else { return nil }
                return await services.lookup.relatedTVSeason(
                    tvID: tvID,
                    seasonNumber: seasonNumber,
                    originalLanguage: originalLanguage,
                    policy: self.lookupPolicy()
                )
            },
            movieDetails: { [weak self] movieID in
                guard let self else { return nil }
                return await services.lookup.movieDetails(movieID: movieID, policy: self.lookupPolicy())
            })
        bindingRef.value = binding
        return DriveDetailLevel(entry: entry, binding: binding)
    }

    /// Creates a per-row picture model for a detail page episode row: 250 ms stay-visible delay, shared 60-request gate,
    /// cancel on disappear, and decoded image bounded by the 96 MiB cache shared with media server posters.
    func makeDetailRowPicture(for entry: NetworkShareEntry, file: TitleDetailFile, folder: DriveFolderRef,
                              query: DriveLookupQuery?, order: Int) -> DriveTilePicture? {
        guard let services, let stable = services.listing.stableSource(for: entry, in: folder) else { return nil }
        let request = DrivePictureRequest(identity: DriveFileIdentity(entry: entry, stable: stable, source: folder.source),
                                          source: stable, isAudio: DriveItemKind(entry) == .audio, title: query,
                                          season: file.season, episode: file.episode, order: order)
        let cache = posterCache
        return DriveTilePicture(request: request, service: services.pictures, sleep: sleepFunction, decode: { picture in
            let key = PosterImageKey(path: picture.cacheKey, pixelWidth: DriveFrameDecoder.pixelWidth)
            if let hit = cache.image(for: key) { return hit }
            let data = picture.imageData
            guard let decoded = await Task.detached(priority: .utility, operation: { DriveFrameDecoder.decode(data: data) }).value,
                  !Task.isCancelled else { return nil }
            let image = NSImage(cgImage: decoded.image, size: NSSize(width: decoded.image.width, height: decoded.image.height))
            cache.insert(image, cost: decoded.cost, for: key)
            return image
        }, gate: requestGate)
    }

    // MARK: Online lookup (spec 3.1 step 1, 5.3)

    /// Asks the seam about the folder's series or film: the overview, the episode titles of the season and the pictures. Which message the page
    /// shows when there is no answer is the library page's own (`TitleDetailEnrichment`).
    func lookupDetail(query: DriveLookupQuery?, season: Int?, isSeries: Bool) async -> DriveDetailLookup {
        guard let services, let query else { return DriveDetailLookup() }
        let policy = lookupPolicy()
        guard policy.persistHistory else { return DriveDetailLookup(enrichment: .none(.historyOff)) }
        guard policy.onlineMatching else { return DriveDetailLookup(enrichment: .none(.matchingOff)) }
        guard policy.onlineNoticeAcknowledged else { return DriveDetailLookup() }
        let lookupOutcome = await ArtworkRequestLane.$current.withValue(.interactive) {
            await services.lookup.lookup(query, policy: policy, includeDetails: true)
        }
        switch lookupOutcome {
        case .noMatch: return DriveDetailLookup(enrichment: .none(.noMatch))
        case .notAllowed: return DriveDetailLookup(enrichment: .none(policy.persistHistory ? (policy.onlineMatching ? .noMatch : .matchingOff) : .historyOff))
        // No lookup service (the live adapter before the back end lands): nothing is said where the overview would be.
        case .unavailable: return DriveDetailLookup()
        case .matched(let match):
            var details = match.details ?? TMDBTitleDetails()
            if details.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false { details.title = match.title }
            if details.overview?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false { details.overview = match.overview }
            var result = DriveDetailLookup(enrichment: .ready(details, freshness: .fresh),
                                           posterRef: match.poster, backdropRef: match.backdrop,
                                           provider: match.provider, providerID: match.providerID)
            if isSeries, let season, match.hasEpisodeStills {
                guard !Task.isCancelled else { return result }
                let episodes = await ArtworkRequestLane.$current.withValue(.interactive) {
                    await services.lookup.seasonEpisodes(of: match, season: season, policy: policy)
                }
                if !episodes.isEmpty {
                    result.seasons[season] = TMDBSeasonDetails(
                        seasonNumber: season, name: nil, overview: nil, airDate: nil, poster: nil,
                        episodes: episodes.map { TMDBEpisodeDetails(number: $0.episode, name: $0.title, overview: nil, airDate: nil, runtimeMinutes: nil, still: nil) })
                }
            }
            return result
        }
    }

    /// Fetches one matched poster, backdrop or cast portrait progressively after the overview has already been shown.
    func fetchLookupImage(_ ref: DriveArtworkRef) async -> NSImage? {
        guard !Task.isCancelled, let services else { return nil }
        let policy = lookupPolicy()
        guard policy.allowsOnlineLookup else { return nil }
        guard let data = await services.lookup.imageData(ref, policy: policy), !Task.isCancelled else { return nil }
        return await Task.detached(priority: .utility) {
            guard !Task.isCancelled else { return nil as DecodedPoster? }
            return DriveFrameDecoder.decode(data: data)
        }.value.map { NSImage(cgImage: $0.image, size: NSSize(width: $0.image.width, height: $0.image.height)) }
            ?? NSImage(data: data)
    }

    // MARK: Pictures (spec 3.1)

    /// The picture of a file of the page: the same request a tile of the folder makes, so the service answers from what it has read.
    func detailFrame(of file: TitleDetailFile, entry: NetworkShareEntry?, folder: DriveFolderRef, query: DriveLookupQuery?) async -> DriveDetailFrame {
        guard let services, let entry, let stable = services.listing.stableSource(for: entry, in: folder) else { return DriveDetailFrame() }
        let identity = DriveFileIdentity(entry: entry, stable: stable, source: folder.source)
        let request = DrivePictureRequest(identity: identity, source: stable, isAudio: DriveItemKind(entry) == .audio, title: query,
                                          season: file.season, episode: file.episode, order: 0)
        var final = services.pictures.cachedState(for: identity) ?? .loading
        if !final.isFinal {
            for await state in services.pictures.pictureStates(for: request) where state.isFinal { final = state; break }
        }
        switch final {
        case .noData: return DriveDetailFrame(image: nil, noData: true)
        case .picture(let picture): return DriveDetailFrame(image: await decode(picture), kind: picture.kind, noData: false)
        case .loading, .generated: return DriveDetailFrame()
        }
    }

    private func decode(_ picture: DrivePicture) async -> NSImage? {
        let key = PosterImageKey(path: picture.cacheKey, pixelWidth: DriveFrameDecoder.pixelWidth)
        if let hit = posterCache.image(for: key) { return hit }
        let data = picture.imageData
        guard let decoded = await Task.detached(priority: .utility, operation: { DriveFrameDecoder.decode(data: data) }).value,
                  !Task.isCancelled else { return nil }
        let image = NSImage(cgImage: decoded.image, size: NSSize(width: decoded.image.width, height: decoded.image.height))
        posterCache.insert(image, cost: decoded.cost, for: key)
        return image
    }
}
