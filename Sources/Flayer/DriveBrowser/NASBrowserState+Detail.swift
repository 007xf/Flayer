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
    func showDetail(_ entry: NetworkShareEntry) {
        disarmDoubleClick()
        guard detail?.entry != entry else { return }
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
                      self.detailRefreshSequence == sequence, self.detail?.entry == entry else { return }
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
                                               entries: files, clicked: entry, stableURLs: stableURLs, watchStates: states)
    }

    func detailOutput(for entry: NetworkShareEntry, entries subset: [NetworkShareEntry]? = nil) -> DriveTitleDetailSource.Output? {
        guard currentFolderRef != nil else { return nil }
        let input = DriveTitleDetailSource.Input(
            driveName: path.first?.title ?? "", folderNames: path.dropFirst().map(\.title), entries: subset ?? files, clicked: entry,
            stableURL: { [self] in stableURL(of: $0) },
            watch: { [self] in watchState(of: $0) })
        return DriveTitleDetailSource.make(input)
    }

    func makeDetailLevel(for entry: NetworkShareEntry, initialOnly: Bool = false) -> DriveDetailLevel? {
        final class BindingRef { weak var value: DriveDetailBinding? }
        let initialEntries: [NetworkShareEntry]? = initialOnly ? [entry] + files.filter { $0.kind == .subtitle } : nil
        guard let services, let folder = currentFolderRef, let output = detailOutput(for: entry, entries: initialEntries) else { return nil }
        let bindingRef = BindingRef()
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
                self.playQueue(entry, queue: self.preferredVisibleEntries(), fromStart: fromStart)
            },
            setWatched: { [weak self, bindingRef] file, watched in
                guard let self, let entry = bindingRef.value?.entry(withID: file.id) else { return }
                self.mark([entry], watched: watched)
            },
            copyName: { [bindingRef] file in
                let raw = bindingRef.value?.entry(withID: file.id)?.name ?? file.title
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(raw, forType: .string)
            },
            readAgain: { [weak self, bindingRef] file in
                guard let entry = bindingRef.value?.entry(withID: file.id),
                      let identity = services.listing.identity(for: entry, in: folder) else { return }
                services.pictures.readAgain([identity])
                self?.resetTilePictureAfterReadAgain(for: entry.id)
            })
        bindingRef.value = binding
        return DriveDetailLevel(entry: entry, binding: binding)
    }

    /// Creates a per-row picture model for a detail page episode row: 250 ms stay-visible delay, shared 60-request gate,
    /// cancel on disappear, and decoded image bounded by the shared 48 MB cache.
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
            guard let decoded = await Task.detached(priority: .utility, operation: { DriveFrameDecoder.decode(data: data) }).value else { return nil }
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
        switch await services.lookup.lookup(query, policy: policy) {
        case .noMatch: return DriveDetailLookup(enrichment: .none(.noMatch))
        case .notAllowed: return DriveDetailLookup(enrichment: .none(policy.persistHistory ? (policy.onlineMatching ? .noMatch : .matchingOff) : .historyOff))
        // No lookup service (the live adapter before the back end lands): nothing is said where the overview would be.
        case .unavailable: return DriveDetailLookup()
        case .matched(let match):
            var details = match.details ?? TMDBTitleDetails()
            if details.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false { details.title = match.title }
            if details.overview?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false { details.overview = match.overview }
            var result = DriveDetailLookup(enrichment: .ready(details, freshness: .fresh),
                                           posterRef: match.poster, backdropRef: match.backdrop, provider: match.provider)
            if isSeries, let season, match.hasEpisodeStills {
                guard !Task.isCancelled else { return result }
                let episodes = await services.lookup.seasonEpisodes(of: match, season: season, policy: policy)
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
        case .picture(let picture): return DriveDetailFrame(image: await decode(picture), noData: false)
        case .loading, .generated: return DriveDetailFrame()
        }
    }

    private func decode(_ picture: DrivePicture) async -> NSImage? {
        let key = PosterImageKey(path: picture.cacheKey, pixelWidth: DriveFrameDecoder.pixelWidth)
        if let hit = posterCache.image(for: key) { return hit }
        let data = picture.imageData
        guard let decoded = await Task.detached(priority: .utility, operation: { DriveFrameDecoder.decode(data: data) }).value else { return nil }
        let image = NSImage(cgImage: decoded.image, size: NSSize(width: decoded.image.width, height: decoded.image.height))
        posterCache.insert(image, cost: decoded.cost, for: key)
        return image
    }
}
