import Foundation

extension CinemaMediaCategory {
    var displayName: String {
        switch self {
        case .movie: return FL("电影")
        case .series: return FL("剧集", context: "series")
        case .anime: return FL("动漫")
        case .collection: return FL("合集")
        case .documentary: return FL("纪录片")
        case .creatorVideo: return FL("创作者视频")
        case .other: return FL("其他")
        }
    }

    /// The title over several titles of this category: a shelf and the page it opens.
    var shelfTitle: String {
        switch self {
        case .movie: return FL("电影", context: "films")
        case .series: return FL("剧集", context: "shelf")
        case .collection: return FL("合集", context: "shelf")
        case .anime, .documentary, .creatorVideo, .other: return displayName
        }
    }
}

extension CinemaSourceKind {
    var displayName: String {
        switch self {
        case .localFolder: return FL("本地文件夹")
        case .removableVolume: return FL("外接磁盘")
        case .webDAV: return FL("WebDAV 网盘")
        case .quarkFS: return FL("夸克网盘")
        case .oneDrive: return "OneDrive"
        case .googleDrive: return "Google Drive"
        case .mountedShare: return FL("局域网共享")
        }
    }
}

/// One physical or remote copy of a film or episode shown in the Cinema detail page's version/source switcher.
struct CinemaSourceCopy: Identifiable, Equatable, Sendable {
    var id: String { entry.id }
    let entry: CinemaEntry
    let sourceName: String
    let sourceKind: CinemaSourceKind?
    let availability: CinemaAvailability
    let badges: [String]
    let isPrimary: Bool

    var isAvailable: Bool { availability == .available }
    var isLocal: Bool {
        switch sourceKind {
        case .localFolder, .removableVolume, .mountedShare: return true
        default: return false
        }
    }
}

/// Detail projection for a curated VOD title inside Private Cinema.
struct CinemaVodDetailState: Equatable, Sendable {
    let snapshot: CinemaVODSnapshot
    let liveTitle: VodTitle?
    let isVodEnabled: Bool
    let isLoading: Bool
}

/// Detail projection for a curated Creator / RSS / Atom / JSON Feed item inside Private Cinema.
struct CinemaCreatorDetailState: Equatable, Sendable {
    let snapshot: CinemaCreatorSnapshot
    let isFeedAvailable: Bool
}

/// Complete detail model for opening any `CinemaTitle` in a Netflix / Apple TV / PS5 detail sheet.
/// - For file-backed titles (local, USB, WebDAV, QuarkFS, OneDrive, Google Drive, mounted share, collections),
///   `homeTitle` is non-nil so the frontend can reuse `TitleDetailModel` & `FlayerTitleDetailService` directly.
/// - For curated VOD or Creator titles, `vodDetail` / `creatorDetail` provide structured metadata & playback metadata.
struct CinemaTitleDetail: Equatable, Sendable {
    let title: CinemaTitle
    let homeTitle: HomeTitle?
    let sourceCopies: [CinemaSourceCopy]
    let episodes: [CinemaEntry]
    let memberFilms: [CinemaTitle]
    let vodDetail: CinemaVodDetailState?
    let creatorDetail: CinemaCreatorDetailState?
    let overview: String?
    let badges: [String]
    let genres: [CinemaGenre]
    let genreNames: [String]
    let categoryDisplayName: String
}

/// Builds unified `CinemaTitleDetail` payloads and bridges file-backed Cinema titles into `TitleDetailModel`
/// and curated VOD titles into `VodStore`.
@MainActor
final class CinemaDetailService {
    init() {}

    /// Builds an immediate, offline-safe detail projection from the current `CinemaTitle` and source list.
    func detail(
        for title: CinemaTitle,
        sources: [CinemaSource],
        vodStore: VodStore? = nil,
        creatorFeeds: [CreatorFeedListing] = []
    ) -> CinemaTitleDetail {
        let sourceMap = Dictionary(sources.map { ($0.id, $0) }, uniquingKeysWith: { _, newer in newer })
        let homeTitle = title.asHomeTitle()
        let primary = title.primaryEntry

        // Collect all copies of the active unit (primary + alternateSources) in deterministic priority order.
        var copyEntries: [CinemaEntry] = []
        if let primary {
            copyEntries.append(primary)
            copyEntries.append(contentsOf: title.alternateSources)
        }
        let sourceCopies = copyEntries.map { entry -> CinemaSourceCopy in
            let owner = entry.sourceID.flatMap { sourceMap[$0] }
            let name: String
            if let owner {
                name = owner.name
            } else if let vodName = entry.vod?.preferredSourceName, !vodName.isEmpty {
                name = vodName
            } else if let feedName = entry.creator?.feedName, !feedName.isEmpty {
                name = feedName
            } else {
                name = FL("本地文件夹")
            }
            return CinemaSourceCopy(
                entry: entry,
                sourceName: name,
                sourceKind: owner?.kind,
                availability: entry.availability,
                badges: CinemaCategorizer.badges(for: entry),
                isPrimary: entry.id == primary?.id
            )
        }

        // Deduplicated episode list for series / anime (selecting the best available copy per (season, episode)).
        let episodes = deduplicatedEpisodes(for: title)

        let vodDetail: CinemaVodDetailState?
        if let vod = primary?.vod ?? title.entries.compactMap(\.vod).first {
            let liveTitle = matchingVodTitle(for: vod, in: vodStore)
            vodDetail = CinemaVodDetailState(
                snapshot: vod,
                liveTitle: liveTitle,
                isVodEnabled: vodStore?.isEnabled ?? false,
                isLoading: vodStore?.isLoadingDetail == true && vodStore?.selectedTitle?.titleKey == vod.titleKey
            )
        } else {
            vodDetail = nil
        }

        let creatorDetail: CinemaCreatorDetailState?
        if let creator = primary?.creator ?? title.entries.compactMap(\.creator).first {
            let available = creatorFeeds.isEmpty ? (creator.hasMedia || creator.canOpenOriginal)
                : creatorFeeds.contains(where: { $0.id == creator.feedID })
            creatorDetail = CinemaCreatorDetailState(snapshot: creator, isFeedAvailable: available)
        } else {
            creatorDetail = nil
        }

        let genreNames = title.genres.map(CinemaCategorizer.genreName)
        return CinemaTitleDetail(
            title: title,
            homeTitle: homeTitle,
            sourceCopies: sourceCopies,
            episodes: episodes,
            memberFilms: title.memberFilms,
            vodDetail: vodDetail,
            creatorDetail: creatorDetail,
            overview: title.overview ?? vodDetail?.liveTitle?.overview ?? vodDetail?.snapshot.overview,
            badges: title.badges,
            genres: title.genres,
            genreNames: genreNames,
            categoryDisplayName: title.category.displayName
        )
    }

    /// Creates a live `TitleDetailModel` reusing Flayer's full TMDB / NFO / season / collection detail loader
    /// whenever `title` has a file-backed `HomeTitle`. Returns `nil` for offline-only, VOD-only, or Creator-only titles.
    func makeHomeDetailModel(for title: CinemaTitle, homeService: FlayerHomeService,
                             ownerAllowsLookup: (@MainActor () -> Bool)? = nil) -> TitleDetailModel? {
        guard let homeTitle = title.asHomeTitle() else { return nil }
        let preferences = homeService.preferences
        let allowed: @MainActor () -> Bool = ownerAllowsLookup ?? { CinemaDetailRules.lookupAllowed(preferences.value) }
        return TitleDetailModel(title: homeTitle, home: homeService, ownerAllowsLookup: allowed)
    }

    /// On-demand hydration of a curated VOD title's live lines & episode list through `VodStore`.
    /// Never persists raw stream URLs back into Cinema SQLite; respects `vodStore.isEnabled`.
    @discardableResult
    func hydrateVodDetail(for snapshot: CinemaVODSnapshot, using vodStore: VodStore) async -> VodTitle? {
        guard !Task.isCancelled, vodStore.isEnabled else { return nil }
        if let existing = matchingVodTitle(for: snapshot, in: vodStore), !existing.needsDetailLoad {
            return existing
        }
        var offers: [VodOffer] = []
        let enabled = vodStore.enabledSources
        if let preferredID = snapshot.preferredSourceID,
           let vodID = snapshot.vodID, !vodID.isEmpty,
           let source = enabled.first(where: { $0.id == preferredID }) {
            offers.append(VodOffer(
                source: source,
                vodID: vodID,
                title: snapshot.title,
                posterURL: snapshot.posterURL,
                year: snapshot.year,
                remarks: snapshot.remarks,
                overview: snapshot.overview,
                typeName: snapshot.typeName,
                area: snapshot.area,
                actors: snapshot.actors,
                director: snapshot.director
            ))
        }
        guard !offers.isEmpty else { return nil }
        let seed = VodTitle(
            id: "cinema-vod:\(snapshot.titleKey)",
            titleKey: snapshot.titleKey,
            title: snapshot.title,
            year: snapshot.year,
            season: snapshot.season,
            posterURL: snapshot.posterURL,
            overview: snapshot.overview,
            remarks: snapshot.remarks,
            offers: offers
        )
        let task = vodStore.openDetail(for: seed, autoProbe: true)
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        guard !Task.isCancelled, vodStore.isEnabled, let selected = vodStore.selectedTitle else { return nil }
        return matchingOffer(in: selected, for: snapshot, store: vodStore)
    }

    // MARK: Helpers

    private func matchingVodTitle(for snapshot: CinemaVODSnapshot, in vodStore: VodStore?) -> VodTitle? {
        guard let vodStore, vodStore.isEnabled else { return nil }
        if let selected = vodStore.selectedTitle,
           let match = matchingOffer(in: selected, for: snapshot, store: vodStore) { return match }
        if let playing = vodStore.playingTitle,
           let match = matchingOffer(in: playing, for: snapshot, store: vodStore) { return match }
        for result in vodStore.results where result.titleKey == snapshot.titleKey {
            if let match = matchingOffer(in: result, for: snapshot, store: vodStore) { return match }
        }
        return nil
    }

    /// A merged catalogue key is not a provider identity. Never play a different
    /// source's lines after the chosen offer has been disabled or reconfigured.
    private func matchingOffer(in title: VodTitle, for snapshot: CinemaVODSnapshot, store: VodStore) -> VodTitle? {
        guard let preferred = snapshot.preferredSourceID, let vodID = snapshot.vodID,
              let active = store.enabledSources.first(where: { $0.id == preferred }),
              let offer = title.offers.first(where: {
                  $0.source.id == preferred && $0.source.baseURL == active.baseURL && $0.vodID == vodID
              }) else { return nil }
        // The provider can supply a missing year while loading details. In that
        // case VodCatalog legitimately upgrades the original title key.
        guard title.titleKey == snapshot.titleKey ||
              (snapshot.year == nil && title.year != nil &&
               title.titleKey == VodNormalizedTitle.titleKey(title: snapshot.title, year: title.year)) else { return nil }
        var result = title
        result.offers = [offer]
        return result
    }

    private func deduplicatedEpisodes(for title: CinemaTitle) -> [CinemaEntry] {
        guard title.category == .series || title.category == .anime || title.entries.contains(where: { $0.episode != nil }) else {
            return []
        }
        struct Key: Hashable {
            let season: Int
            let episode: Int?
            let fallbackID: String?
        }
        var seen = Set<Key>()
        var result: [CinemaEntry] = []
        for entry in title.entries where entry.vod == nil && entry.creator == nil {
            let key = Key(
                season: entry.season ?? 1,
                episode: entry.episode.flatMap { $0 > 0 ? $0 : nil },
                fallbackID: (entry.episode ?? 0) > 0 ? nil : entry.id
            )
            if seen.insert(key).inserted {
                result.append(entry)
            }
        }
        return result
    }
}
