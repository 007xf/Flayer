import AppKit
import Combine
import SwiftUI

/// Everything a snapshot of the detail page needs to show it settled, without a library, a poster store or a network: the local
/// reading, the TMDB state, the pictures (drawn in code) and a few view choices. Only the snapshot renderer sets one (through the
/// environment); with one present the model starts from it and starts no task.
struct TitleDetailFixture {
    var local: TitleDetailLocal
    var enrichment: TitleDetailEnrichment<TMDBTitleDetails>?
    var seasons: [Int: TMDBSeasonDetails] = [:]
    var backdrop: NSImage?
    var tmdbBackdrop: NSImage?
    var images: [TMDBDetailImage: NSImage] = [:]
    /// The frames of local files that stand in for stills (and the poster slot), by file.
    var frames: [URL: NSImage] = [:]
    var missing: Set<Int64> = []
    var selectedSeason: TitleDetailSeason.ID?
    var overviewExpanded = false
    /// No poster in the wall's store and none from TMDB (the no-art case).
    var hidesPoster = false
    /// The page is scrolled to its list: the sticky title and play button show in the top row.
    var scrolled = false
    /// Optional explicit scroll section ID (`"detail-cast"`, `"detail-info"`) used by drive detail snapshots when `scrolled` is true.
    var scrollTargetID: String? = nil
    /// A drive page: the drive sent no data for the clicked file.
    var driveNoData = false
    /// A drive page: the matched poster (else the generated one).
    var poster: NSImage?
    /// Snapshot drive lookup for Home detail rows; nil falls back to `home?.drives` and `RemoteDriveRegistry.live`.
    var drives: (any RemoteDriveResolving)? = nil
}

private struct TitleDetailFixtureKey: EnvironmentKey {
    static let defaultValue: TitleDetailFixture? = nil
}

extension EnvironmentValues {
    var titleDetailFixture: TitleDetailFixture? {
        get { self[TitleDetailFixtureKey.self] }
        set { self[TitleDetailFixtureKey.self] = newValue }
    }
}

/// The state of one title's page and the work that fills it. The local reading comes first (a provisional one is built from the wall's
/// own title at once, so that the first frame is complete), TMDB enrichment follows as a stream, and pictures arrive as they are decoded.
/// Local content never waits for TMDB.
@MainActor
final class TitleDetailModel: ObservableObject {
    /// The library title the page shows; nil on a drive page.
    let title: HomeTitle?
    /// The drive item the page shows (drive-browser spec 5); nil on a library page.
    let drive: DriveDetailBinding?
    private let home: FlayerHomeService?
    private let fixture: TitleDetailFixture?
    private var driveObservation: AnyCancellable?

    @Published private(set) var local: TitleDetailLocal
    /// nil until the stream has said anything (the overview area is then empty rather than a skeleton that may not be needed).
    @Published private(set) var enrichment: TitleDetailEnrichment<TMDBTitleDetails>?
    @Published private(set) var seasonData: [Int: TMDBSeasonDetails] = [:]
    @Published private(set) var poster: NSImage?
    @Published private(set) var backdrop: NSImage?
    @Published private(set) var tmdbBackdrop: NSImage?
    @Published private(set) var graded: HomeBackdrop.Result?
    @Published private(set) var missing: Set<Int64> = []
    @Published private(set) var images: [TMDBDetailImage: NSImage] = [:]
    @Published private(set) var frames: [URL: NSImage] = [:]
    @Published var selectedSeason: TitleDetailSeason.ID?
    /// Drive page: the drive sent no data for the clicked file (the notice above the card).
    @Published private(set) var driveNoData = false

    private struct DriveLookupKey: Equatable {
        var query: DriveLookupQuery?
        var season: Int?
        var isSeries: Bool
    }

    private var children: [Task<Void, Never>] = []
    private var missingTask: Task<Void, Never>?
    private var runGeneration = 0
    private var localReloadGeneration = 0
    /// In-flight Home local reload task (DB-only first, then folder discovery); exposed for tests to await discovery completion.
    private(set) var localReloadTask: Task<Void, Never>?
    private var requestedSeasons = Set<Int>()
    private var requestedImages = Set<TMDBDetailImage>()
    private var requestedFrames = Set<URL>()
    private var driveRowPictures: [Int64: DriveTilePicture] = [:]
    private var driveRunStarted = false
    private var driveLookupKey: DriveLookupKey?
    private var driveLookupTask: Task<Void, Never>?
    private var driveLookupImageTasks: [Task<Void, Never>] = []
    private var gradedSource: NSImage?

    var tmdb: TMDBTitleDetails? {
        if case .ready(let details, _)? = enrichment { return details }
        return nil
    }

    var isFixture: Bool { fixture != nil }
    var drives: any RemoteDriveResolving { fixture?.drives ?? home?.drives ?? RemoteDriveRegistry.live }

    init(title: HomeTitle, home: FlayerHomeService?, fixture: TitleDetailFixture? = nil) {
        self.title = title
        self.drive = nil
        self.home = home
        self.fixture = fixture
        if let fixture {
            local = fixture.local
            enrichment = fixture.enrichment
            seasonData = fixture.seasons
            backdrop = fixture.backdrop
            tmdbBackdrop = fixture.tmdbBackdrop
            images = fixture.images
            frames = fixture.frames
            missing = fixture.missing
            selectedSeason = fixture.selectedSeason ?? TitleDetailEpisodes.initialSeason(fixture.local)
            if !fixture.hidesPoster { poster = home?.posters.cachedUpdate(for: title, pixelWidth: FlayerMetrics.posterPixelWidth)?.image }
            if let source = fixture.tmdbBackdrop ?? fixture.backdrop ?? poster {
                graded = HomeBackdrop.prepare(from: source)
                gradedSource = source
            }
        } else {
            local = Self.provisional(title)
            selectedSeason = TitleDetailEpisodes.initialSeason(local)
            poster = home?.posters.cachedUpdate(for: title, pixelWidth: FlayerMetrics.posterPixelWidth)?.image
            if let poster, let cached = HomeBackdrop.cachedResult(for: poster) { graded = cached; gradedSource = poster }
        }
    }

    /// The page of a drive item. A fixture (snapshots only) fills it settled and starts no task.
    init(drive: DriveDetailBinding, fixture: TitleDetailFixture? = nil) {
        title = nil
        self.drive = drive
        home = nil
        self.fixture = fixture
        if let fixture {
            local = fixture.local
            enrichment = fixture.enrichment
            seasonData = fixture.seasons
            backdrop = fixture.backdrop
            tmdbBackdrop = fixture.tmdbBackdrop
            images = fixture.images
            frames = fixture.frames
            missing = fixture.missing
            driveNoData = fixture.driveNoData
            selectedSeason = fixture.selectedSeason ?? TitleDetailEpisodes.initialSeason(fixture.local)
            if !fixture.hidesPoster { poster = fixture.poster ?? drive.generatedPoster }
            if let source = fixture.tmdbBackdrop ?? fixture.backdrop ?? poster {
                graded = HomeBackdrop.prepare(from: source)
                gradedSource = source
            }
        } else {
            local = drive.local
            selectedSeason = TitleDetailEpisodes.initialSeason(drive.local)
            poster = drive.generatedPoster
            driveObservation = drive.$local.dropFirst().sink { [weak self] next in self?.driveLocalChanged(next) }
        }
    }

    /// A reading built from the wall's own title: the files it knows, with no technical facts. It is replaced by the real one.
    static func provisional(_ title: HomeTitle) -> TitleDetailLocal {
        let files = title.items.map { item in
            let parsed = item.url.isFileURL ? MediaTitleParser.parse(url: item.url) : MediaTitleParser.parse(path: item.url.path)
            return TitleDetailFile(id: item.id, url: item.url, title: item.title, season: item.season, episode: item.episode,
                                   episodeTitle: parsed.episodeTitle, duration: item.duration,
                                   resumePosition: item.resumePosition, watched: item.watched, lastPlayed: item.lastPlayed)
        }
        return TitleDetailLocal(titleKey: title.key, displayTitle: title.displayTitle, year: title.year,
                                kind: title.kind == .series ? .series : .film, files: files, preferredFileID: title.resumeItem.id,
                                fileExists: { _ in true })
    }

    // MARK: Loading

    /// Reads the local details, then follows TMDB. Cancelled (and restarted) when the title, the interface language or the matching and
    /// history preferences change.
    func run() async {
        if let drive { await runDrive(drive); return }
        guard fixture == nil, let home, let title = self.title else { return }
        stop()
        runGeneration &+= 1
        let generation = runGeneration
        localReloadGeneration &+= 1
        let reloadSeq = localReloadGeneration
        requestedSeasons = []
        requestedImages = []
        requestedFrames = []
        let service = home.titleDetail
        children.append(Task { [weak self] in
            for await update in home.posters.updates(for: title, pixelWidth: FlayerMetrics.posterPixelWidth) {
                guard !Task.isCancelled, let self, self.runGeneration == generation else { break }
                self.setPoster(update.image)
            }
        })
        var tmdbTask: Task<Void, Never>?
        for await detail in service.localDetailsUpdates(for: title) {
            guard !Task.isCancelled, runGeneration == generation, detail.titleKey == title.key else { return }
            // A row action that reloaded the list in the meantime owns the rows; the online details and the backdrop still start here.
            if localReloadGeneration == reloadSeq { applyHomeLocal(detail) }
            if tmdbTask == nil {
                children.append(Task { [weak self] in
                    let image = await service.localBackdrop(for: detail)
                    guard !Task.isCancelled, let self, self.runGeneration == generation else { return }
                    self.setBackdrop(image)
                })
                let task = Task { [weak self] in
                    for await state in service.titleDetails(for: title) {
                        guard !Task.isCancelled, let self, self.runGeneration == generation, self.title?.key == title.key else { break }
                        self.enrichment = state
                        if case .ready(let details, _) = state {
                            self.requestSeasonForSelection()
                            self.loadArt(details)
                        }
                    }
                }
                tmdbTask = task
                children.append(task)
            }
        }
        if let tmdbTask {
            await tmdbTask.value
        }
    }

    private func applyHomeLocal(_ detail: TitleDetailLocal) {
        local = detail
        if selectedSeason.map({ id in detail.seasons.contains { $0.id == id } }) != true {
            selectedSeason = TitleDetailEpisodes.initialSeason(detail)
        }
        requestSeasonForSelection()
        missingTask?.cancel()
        missingTask = Task { [weak self] in await self?.refreshMissing() }
    }

    func stop() {
        runGeneration &+= 1
        localReloadGeneration &+= 1
        localReloadTask?.cancel()
        localReloadTask = nil
        missingTask?.cancel()
        missingTask = nil
        stopDriveWork()
        for picture in driveRowPictures.values { picture.disappear() }
        driveRowPictures = [:]
    }

    private func stopDriveWork() {
        for task in children { task.cancel() }
        children = []
        cancelDriveLookup()
        driveRunStarted = false
        driveLookupKey = nil
    }

    /// Resets non-online episode-row pictures in place so online stills appear when lookup becomes allowed without reopening the page (consent:N4).
    func resetDriveRowPicturesForOnlineLookup() {
        for picture in driveRowPictures.values {
            if case .picture(let pic) = picture.state, pic.kind == .onlineStill || pic.kind == .onlineBackdrop { continue }
            picture.reset()
        }
    }

    private func cancelDriveLookup() {
        driveLookupTask?.cancel()
        driveLookupTask = nil
        for task in driveLookupImageTasks { task.cancel() }
        driveLookupImageTasks = []
    }

    private func lookupKey(for drive: DriveDetailBinding) -> DriveLookupKey {
        DriveLookupKey(query: drive.query, season: drive.season, isSeries: drive.local.kind == .series)
    }

    /// Per-row picture model for a drive detail episode row (250 ms rule, shared 60-request gate, cancel and drop decoded image on disappear).
    func drivePicture(for fileID: Int64, order: Int) -> DriveTilePicture? {
        guard fixture == nil, let drive else { return nil }
        if let existing = driveRowPictures[fileID] { return existing }
        guard let file = local.files.first(where: { $0.id == fileID }),
              let model = drive.rowPicture(file, order) else { return nil }
        driveRowPictures[fileID] = model
        return model
    }

    private func setPoster(_ image: NSImage) {
        poster = image
        regrade()
    }

    private func setBackdrop(_ image: NSImage?) {
        backdrop = image
        regrade()
    }

    /// The ground of the card is the graded, blurred copy of the TMDB backdrop, else the local frame, else the poster.
    private func regrade() {
        guard fixture == nil, let source = tmdbBackdrop ?? backdrop ?? poster, source !== gradedSource else { return }
        gradedSource = source
        children.append(Task { [weak self] in
            let result = await HomeBackdrop.prepareOffMain(source)
            guard !Task.isCancelled, let self, self.gradedSource === source else { return }
            withAnimation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: FlayerAccessibility.reduceMotion)) { self.graded = result }
        })
    }

    private func loadArt(_ details: TMDBTitleDetails) {
        if let backdrop = details.backdrop {
            children.append(Task { [weak self] in
                guard let self, let image = await self.fetch(backdrop, width: FlayerMetrics.detailBackdropPixelWidth), !Task.isCancelled else { return }
                withAnimation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: FlayerAccessibility.reduceMotion)) { self.tmdbBackdrop = image }
                self.regrade()
            })
        }
        // The wall's poster wins; TMDB's only stands in when the wall has none.
        if poster == nil, let remote = details.poster {
            children.append(Task { [weak self] in
                guard let self, let image = await self.fetch(remote, width: FlayerMetrics.posterPixelWidth), self.poster == nil, !Task.isCancelled else { return }
                self.setPoster(image)
            })
        }
        for member in TitleDetailCast.items(details) {
            if let profile = member.profile { request(profile, width: FlayerMetrics.detailProfilePixelWidth) }
        }
    }

    /// A picture of the TMDB payload for a row or an avatar, requested once; it arrives in `images`.
    func request(_ image: TMDBDetailImage, width: Int) {
        guard fixture == nil, requestedImages.insert(image).inserted else { return }
        children.append(Task { [weak self] in
            guard let self, let decoded = await self.fetch(image, width: width), !Task.isCancelled else { return }
            withAnimation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: FlayerAccessibility.reduceMotion)) { self.images[image] = decoded }
        })
    }

    /// The frame of a local file (an episode row's still when TMDB has none), decoded off the main actor.
    func requestFrame(_ url: URL, width: Int = FlayerMetrics.detailStillPixelWidth) {
        if let drive { requestDriveFrame(url, drive: drive); return }
        guard fixture == nil, let home, requestedFrames.insert(url).inserted else { return }
        children.append(Task { [weak self] in
            guard let decoded = await home.posters.image(at: url, pixelWidth: width), !Task.isCancelled else { return }
            self?.frames[url] = decoded
        })
    }

    private func fetch(_ image: TMDBDetailImage, width: Int) async -> NSImage? {
        guard let home, let title else { return nil }
        return await home.titleDetail.onlineImage(image, for: title, pixelWidth: width)
    }

    // MARK: Seasons

    func select(season id: TitleDetailSeason.ID) {
        selectedSeason = id
        requestSeasonForSelection()
    }

    /// A numbered season (and the specials) asks for its TMDB data when it is shown. The unnumbered group (file names without a
    /// season, as most anime releases are named) asks, once TMDB's season list is there, for the seasons its episode numbers fall in.
    private func requestSeasonForSelection() {
        guard fixture == nil, title != nil, local.kind == .series, let id = selectedSeason else { return }
        if let number = id.seasonNumber {
            requestSeason(number)
        } else if id == .unnumbered, let seasons = tmdb?.seasons, let group = local.seasons.first(where: { $0.id == .unnumbered }) {
            for number in TitleDetailEpisodes.tmdbSeasons(forUnnumbered: group, seasons: seasons) { requestSeason(number) }
        }
    }

    private func requestSeason(_ number: Int) {
        guard let home, let title = self.title, requestedSeasons.insert(number).inserted else { return }
        let original = tmdb?.originalLanguage
        children.append(Task { [weak self] in
            for await state in home.titleDetail.seasonDetails(for: title, seasonNumber: number, originalLanguage: original) {
                if Task.isCancelled { break }
                if case .ready(let season, _) = state {
                    withAnimation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: FlayerAccessibility.reduceMotion)) { self?.seasonData[number] = season }
                    for episode in season.episodes { if let still = episode.still { self?.request(still, width: FlayerMetrics.detailStillPixelWidth) } }
                }
            }
        })
    }

    // MARK: Files

    /// Which files are not on disk: checked off the main actor, for file URLs only (an unmounted volume counts as missing).
    func refreshMissing() async {
        guard fixture == nil, drive == nil else { return }
        let files = local.files.filter { $0.url.isFileURL }.map { ($0.id, $0.url.path) }
        let gone = await Task.detached(priority: .utility) { () -> Set<Int64> in
            Set(files.filter { !FileManager.default.fileExists(atPath: $0.1) }.map(\.0))
        }.value
        if !Task.isCancelled, gone != missing { missing = gone }
    }

    // MARK: Playing & row actions

    var historyOn: Bool {
        if let drive { return drive.historyOn() }
        return home?.preferences.value.persistHistory ?? false
    }

    /// Marks every copy of the row watched or unwatched in the library and reloads the page's local reading.
    func markWatched(fileID: Int64, watched: Bool, drives: any RemoteDriveResolving = RemoteDriveRegistry.live) {
        if let drive {
            drive.mark(fileID: fileID, watched: watched)
            return
        }
        children.append(Task { [weak self] in
            await self?.markWatchedAndReload(fileID: fileID, watched: watched, drives: drives)
        })
    }

    @discardableResult
    func markWatchedAndReload(fileID: Int64, watched: Bool,
                              drives: any RemoteDriveResolving = RemoteDriveRegistry.live) async -> DriveMarkResult {
        guard drive == nil, let home, let file = local.files.first(where: { $0.id == fileID }) else {
            return DriveMarkResult()
        }
        let sources: [MediaSource] = file.allURLs.map { url in
            if url.isFileURL {
                return MediaSource(url: url, kind: .file, title: url.deletingPathExtension().lastPathComponent)
            }
            return MediaPersistence.source(forURL: url, drives: drives)
                ?? MediaSource(url: url, kind: .url, title: url.deletingPathExtension().lastPathComponent)
        }
        let result = home.library.setWatched(sources, watched: watched, persistHistory: home.preferences.value.persistHistory)
        guard !result.historyOff else { return result }
        home.model.refresh()
        await reloadHomeLocal()
        return result
    }

    /// Removes every copy of the row from the recent list and reloads the page's local reading.
    func removeFromRecent(fileID: Int64) {
        guard drive == nil else { return }
        children.append(Task { [weak self] in
            await self?.removeFromRecentAndReload(fileID: fileID)
        })
    }

    func removeFromRecentAndReload(fileID: Int64) async {
        guard drive == nil, let home, let title, let file = local.files.first(where: { $0.id == fileID }) else { return }
        var ids = Set(file.allMediaIDs)
        for url in file.allURLs {
            if let id = home.library.item(for: url)?.id, id > 0 {
                ids.insert(id)
            }
        }
        guard !ids.isEmpty else { return }
        let removesWholeTitle = !title.mediaIDs.isEmpty && Set(title.mediaIDs).isSubset(of: ids)
        home.library.removeFromRecent(mediaIDs: Array(ids), titleKeys: removesWholeTitle ? title.memberKeys : [])
        home.model.refresh()
        await reloadHomeLocal()
    }

    private func reloadHomeLocal() async {
        guard fixture == nil, drive == nil, let home, let title else { return }
        let generation = runGeneration
        localReloadGeneration &+= 1
        let reloadSeq = localReloadGeneration
        localReloadTask?.cancel()
        let service = home.titleDetail
        await withCheckedContinuation { (firstApplied: CheckedContinuation<Void, Never>) in
            var resumed = false
            let resumeOnce = {
                guard !resumed else { return }
                resumed = true
                firstApplied.resume()
            }
            localReloadTask = Task { [weak self] in
                defer { resumeOnce() }
                for await detail in service.localDetailsUpdates(for: title) {
                    guard !Task.isCancelled, let self,
                          self.runGeneration == generation,
                          self.localReloadGeneration == reloadSeq,
                          detail.titleKey == title.key else { return }
                    self.applyHomeLocal(detail)
                    resumeOnce()
                }
            }
        }
    }

    /// Opens an alternate copy of an episode row from the context menu using that copy's own resume position.
    func playAlternate(url: URL, fileID: Int64, session: FlayerSession,
                       drives: (any RemoteDriveResolving)? = nil) {
        guard drive == nil, let file = local.files.first(where: { $0.id == fileID }),
              let alternate = file.alternateSources.first(where: { $0.url == url }) else { return }
        play(alternate.continueRequest, session: session, drives: drives)
    }

    /// Opens a file of the title, replacing the playlist with the title's episodes in order,
    /// and remembers that this page started playback so the app returns here when media closes.
    func play(_ request: FlayerOpenRequest, session: FlayerSession,
              drives: (any RemoteDriveResolving)? = nil) {
        if let drive {
            // A drive file is opened through its provider (the browser resolves the address and builds the queue); the request only says
            // which file and whether to start over.
            guard case .url(let url) = request.source, let file = local.files.first(where: { $0.url == url }) else { return }
            drive.play(file, request.startTime == 0)
            return
        }
        guard let title else { return }
        let resolver = drives ?? home?.drives ?? session.home.drives
        var originURLs = TitleDetailQueueBuilder.originURLs(for: local)
        if case .url(let targetURL) = request.source {
            let queue = TitleDetailQueueBuilder.sources(for: local, targetURL: targetURL, missing: missing, drives: resolver)
            if !queue.isEmpty {
                session.controller.playlist.load(sources: queue)
                if let current = TitleDetailQueueBuilder.currentSource(for: targetURL, in: queue) {
                    session.controller.playlist.setCurrent(current)
                }
            }
            originURLs.insert(targetURL)
        }
        session.ui.navigation.playbackStartedFromDetail(key: title.key, urls: originURLs)
        session.home.opener(request)
    }

    // MARK: Drive page

    /// Looks the title up online through the seam while the clicked file's picture is read; the local content never waits for either.
    private func runDrive(_ drive: DriveDetailBinding) async {
        guard fixture == nil else { return }
        stopDriveWork()
        requestedFrames = []
        driveRunStarted = true
        regrade()
        if drive.canLookUp { resetDriveRowPicturesForOnlineLookup() }
        if let file = local.playbackFile { requestDriveFrame(file.url, drive: drive) }
        guard drive.canLookUp else { return }
        let key = lookupKey(for: drive)
        driveLookupKey = key
        let task = Task<Void, Never> { [weak self] in await self?.runDriveLookup(drive, key: key) }
        driveLookupTask = task
        await task.value
    }

    private func runDriveLookup(_ drive: DriveDetailBinding, key: DriveLookupKey) async {
        enrichment = .loading
        let result = await drive.lookup()
        guard !Task.isCancelled, driveLookupKey == key else { return }
        withAnimation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: FlayerAccessibility.reduceMotion)) {
            enrichment = result.enrichment
            seasonData = result.seasons
            if !result.images.isEmpty { images.merge(result.images) { _, new in new } }
            if let image = result.backdrop { tmdbBackdrop = image }
        }
        if let image = result.poster { setPoster(image) } else { regrade() }
        // Fetch poster, backdrop and cast portraits progressively after overview & episodes are already displayed.
        if result.poster == nil, let ref = result.posterRef {
            driveLookupImageTasks.append(Task { [weak self] in
                guard !Task.isCancelled, let image = await drive.lookupImage(ref), !Task.isCancelled, let self, self.driveLookupKey == key else { return }
                self.setPoster(image)
            })
        }
        if result.backdrop == nil, let ref = result.backdropRef {
            driveLookupImageTasks.append(Task { [weak self] in
                guard !Task.isCancelled, let image = await drive.lookupImage(ref), !Task.isCancelled, let self, self.driveLookupKey == key else { return }
                withAnimation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: FlayerAccessibility.reduceMotion)) {
                    self.tmdbBackdrop = image
                }
                self.regrade()
            })
        }
        if case .ready(let details, _)? = result.enrichment, let provider = result.provider {
            let profiles = TitleDetailCast.items(details).compactMap(\.profile)
            if !profiles.isEmpty {
                driveLookupImageTasks.append(Task { [weak self] in
                    let maxConcurrent = 4
                    await withTaskGroup(of: (TMDBDetailImage, NSImage?).self) { group in
                        var next = 0
                        for _ in 0..<min(maxConcurrent, profiles.count) {
                            let profile = profiles[next]
                            next += 1
                            let ref = DriveArtworkRef(provider: provider, id: "profile:" + profile.path)
                            group.addTask {
                                guard !Task.isCancelled else { return (profile, nil) }
                                return (profile, await drive.lookupImage(ref))
                            }
                        }
                        while let (profile, image) = await group.next() {
                            guard !Task.isCancelled, let self, self.driveLookupKey == key else { group.cancelAll(); break }
                            if let image {
                                withAnimation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: FlayerAccessibility.reduceMotion)) {
                                    self.images[profile] = image
                                }
                            }
                            if next < profiles.count {
                                let upcoming = profiles[next]
                                next += 1
                                let ref = DriveArtworkRef(provider: provider, id: "profile:" + upcoming.path)
                                group.addTask {
                                    guard !Task.isCancelled else { return (upcoming, nil) }
                                    return (upcoming, await drive.lookupImage(ref))
                                }
                            }
                        }
                    }
                })
            }
        }
    }

    /// The frame of the clicked drive file (used as the header card's ground and no-data check); episode rows use `drivePicture(for:order:)`.
    private func requestDriveFrame(_ url: URL, drive: DriveDetailBinding) {
        guard fixture == nil, requestedFrames.insert(url).inserted, let file = local.files.first(where: { $0.url == url }) else { return }
        let pinned = file.id == local.pinnedFileID
        guard pinned else { return }
        children.append(Task { [weak self] in
            let result = await drive.frame(file)
            guard !Task.isCancelled, let self else { return }
            if let image = result.image {
                setBackdrop(image)
            }
            driveNoData = result.noData
        })
    }

    /// 重新读取: forgets the failure of the clicked file and reads its picture again.
    func readDriveFrameAgain() {
        guard let drive, let file = local.playbackFile else { return }
        drive.readAgain(file)
        driveNoData = false
        requestedFrames.remove(file.url)
        driveRowPictures[file.id]?.reset()
        requestDriveFrame(file.url, drive: drive)
    }

    private func driveLocalChanged(_ next: TitleDetailLocal) {
        local = next
        if selectedSeason.map({ id in next.seasons.contains { $0.id == id } }) != true { selectedSeason = TitleDetailEpisodes.initialSeason(next) }
        guard let drive, fixture == nil, driveRunStarted else { return }
        let nextKey = lookupKey(for: drive)
        guard nextKey != driveLookupKey else { return }
        cancelDriveLookup()
        if drive.canLookUp {
            driveLookupKey = nextKey
            driveLookupTask = Task { [weak self] in await self?.runDriveLookup(drive, key: nextKey) }
        } else {
            driveLookupKey = nil
            enrichment = nil
            seasonData = [:]
        }
    }

    deinit {
        localReloadTask?.cancel()
        missingTask?.cancel()
        for task in children { task.cancel() }
        driveLookupTask?.cancel()
        for task in driveLookupImageTasks { task.cancel() }
    }
}
