import AppKit
import Foundation
import SwiftUI

extension FlayerSession {
    /// True once `cinema` has been instantiated (lets launch-time preference sync skip allocation until opened).
    var hasCinemaLoaded: Bool { cinemaStorage != nil }

    /// Private Cinema (`影院`) façade — completely separate from `driveBrowser` (`NAS 与媒体库`).
    /// Created lazily on first use with a dedicated WAL SQLite connection (avoiding main-actor lock contention
    /// with `MediaLibrary`), sharing the poster store, watch-state stream, VOD store, Creator subscriptions,
    /// and playback coordinator.
    var cinema: CinemaService {
        if let existing = cinemaStorage { return existing }
        let library = controller.library
        let store: CinemaStore
        if library.databaseURL.path != ":memory:",
           let opened = try? CinemaStore(path: library.databaseURL.path, artworkDirectories: library.artworkDirectories) {
            store = opened
        } else if let db = library.database,
                  let opened = try? CinemaStore(database: db, artworkDirectories: library.artworkDirectories) {
            store = opened
        } else {
            store = try! CinemaStore(path: ":memory:", artworkDirectories: library.artworkDirectories)
        }

        let artwork = CinemaArtworkService(
            posters: home.posters,
            allowsOnlineEnrichment: { [weak self] in
                guard let self else { return false }
                let prefs = (self.attachedPreferences ?? .shared).value
                return prefs.persistHistory && prefs.allowsOnlinePosterMatching && prefs.cinema.onlineEnrichment
            },
            artworkDirectories: library.artworkDirectories
        )

        let service = CinemaService(
            library: library,
            store: store,
            artwork: artwork,
            preferencesProvider: { [weak self] in self?.attachedPreferences ?? .shared },
            drivesProvider: { .live },
            playlistProvider: { [weak self] in self?.controller.playlist },
            opener: { [weak self] request in _ = self?.open(request) },
            playVod: { [weak self] snapshot, episode, fromStart in
                guard let self, (self.attachedPreferences ?? .shared).value.vodEnabled else { return false }
                let vodStore = self.vod
                guard vodStore.isEnabled else { return false }
                guard let hydrated = await self.cinema.detailService.hydrateVodDetail(for: snapshot, using: vodStore),
                      let source = vodStore.playbackSource(for: hydrated, episode: episode) else {
                    return false
                }
                _ = self.open(FlayerOpenRequest(source: .url(source.url), startTime: fromStart ? 0 : nil))
                return true
            },
            playCreator: { [weak self] snapshot, originalOnly in
                guard let self else { return false }
                do {
                    _ = try await self.openSubscriptionItem(
                        feed: snapshot.feedID,
                        item: snapshot.itemID,
                        originalOnly: originalOnly
                    )
                    return true
                } catch {
                    return false
                }
            },
            vodStoreProvider: { [weak self] in
                guard let self, (self.attachedPreferences ?? .shared).value.vodEnabled else { return nil }
                return self.vod
            },
            vodLookupEnabled: { [weak self] in
                guard let self else { return false }
                // An unopened store will use these same preferences; never start it to read a badge.
                return self.hasVodLoaded ? self.vod.isEnabled : (self.attachedPreferences ?? .shared).value.vodEnabled
            },
            creatorFeedsLoader: { [weak self] in
                guard let self else { return [] }
                let prefs = self.attachedPreferences ?? .shared
                guard prefs.creatorGrant != nil else { return [] }
                return (try? await self.creatorSubscriptions.subscriptions()) ?? []
            }
        )
        cinemaStorage = service
        return service
    }
}

// MARK: - The cinema page's own state

/// What the page keeps while it is away: playback takes the whole home view down, and the page must come back where it was.
@MainActor @Observable
final class CinemaPageState {
    /// The first load has ended; later refreshes never show the skeleton again.
    var hasLoadedOnce = false
    /// Non-nil while the page is browsing full screen.
    var fullBrowse: CinemaFullBrowseRestore?
    /// The title that had the focus; it gets it back after the detail layer or a playback.
    var focusedTitleID: String?
    /// The title whose poster was clicked in the shelves: a second click plays it (the first click's detail layer covers the poster).
    var armedTitleID: String?
    /// A title that is being opened (a second trigger does nothing).
    var openingTitleID: String?
    var heroIndex = 0
    var searchExpanded = false
    /// 无法从影院移除：… of the last removal from the page's menus; the error strip shows it until it is dismissed (spec 2.5).
    var removalFailure: String?
    /// 显示全部 on 最近添加 shows the grid without setting a filter; the reset and the display switch end it.
    var showsGridForJump = false
    /// The shelf that opened the grid, kept across a page rebuild and cleared when its filter no longer applies.
    var openedShelf: CinemaShelfJump?
    /// The sources form is on screen (a second request does nothing).
    var sourcesFormOpen = false
    /// Closes the sources form when the cinema is switched off while it is open (set by the form).
    @ObservationIgnored var dismissSources: (() -> Void)?
}

/// What full browsing has to put back when it ends.
struct CinemaFullBrowseRestore: Equatable {
    var wasFullscreen: Bool
    var sidebarWasHidden: Bool
}

private let cinemaPageKey = FlayerSessionSlotKey<CinemaPageState>("cinema.page")
private let cinemaSnapshotKey = FlayerSessionSlotKey<CinemaPageFixture>("cinema.snapshot")
private let cinemaDetailSnapshotKey = FlayerSessionSlotKey<CinemaDetailFixture>("cinema.detailSnapshot")
private let cinemaRemovalKey = FlayerSessionSlotKey<CinemaRemovalConfirmer>("cinema.removalConfirmer")

extension FlayerSession {
    var cinemaPreferences: FlayerPreferences { (attachedPreferences ?? FlayerPreferencesStore.shared).value }

    /// The cinema switch (with its 影视 master switch).
    var cinemaOn: Bool { cinemaPreferences.allowsLocal(.cinema) }
    /// The creator switch: creators' items and the shelf of creators' picks.
    var creatorOn: Bool { cinemaPreferences.allowsVod(.creatorSubscriptions) }
    /// The file organizer (it hangs under the cinema).
    var organizerOn: Bool { cinemaPreferences.allowsLocal(.fileOrganizer) }
    var historyOn: Bool { cinemaPreferences.persistHistory }

    /// The page's state, made on first use. Reading it never builds the service.
    var cinemaPage: CinemaPageState { slots.value(for: cinemaPageKey, orInsert: { CinemaPageState() }) }
    /// The page's state when it has been made; nil otherwise (so that asking does not make one).
    var cinemaPageStorage: CinemaPageState? { slots.value(for: cinemaPageKey) }

    /// What a render surface hands to the page. Only the snapshot gallery sets it.
    var snapshotCinema: CinemaPageFixture? {
        get { slots.value(for: cinemaSnapshotKey) }
        set { slots.set(newValue, for: cinemaSnapshotKey) }
    }

    /// What a render surface hands to the detail layer. Only the snapshot gallery sets it; the layer reads it before the service.
    var snapshotCinemaDetail: CinemaDetailFixture? {
        get { slots.value(for: cinemaDetailSnapshotKey) }
        set { slots.set(newValue, for: cinemaDetailSnapshotKey) }
    }

    /// Asks the removal question. A test puts its own answer in `cinemaRemovalConfirmer.confirm`.
    var cinemaRemovalConfirmer: CinemaRemovalConfirmer {
        slots.value(for: cinemaRemovalKey, orInsert: { [weak self] in
            CinemaRemovalConfirmer { prompt in await CinemaRemovalConfirmer.dialog(window: self?.window)(prompt) }
        })
    }

    /// Opens the form of 管理来源 as a sheet on the main window (or a panel without one). Does nothing with the cinema off, or while the
    /// form is already open. Every change in the form takes effect at once; the form ends with 完成 or Esc, and a scan goes on after it.
    func presentCinemaSources(tab: CinemaSourcesTab = .sources) {
        guard cinemaOn else { return }
        let page = cinemaPage
        guard !page.sourcesFormOpen else { return }
        page.sourcesFormOpen = true
        let host = window ?? NSApp.keyWindow ?? NSApp.mainWindow
        Task { [weak self] in
            let _: Bool? = await FlayerDialog.run(window: host, width: FlayerMetrics.cinemaSourcesDialogWidth) { finish in
                if let self { CinemaSourcesDialog(session: self, initialTab: tab) { finish(true) } } else { Color.clear.onAppear { finish(nil) } }
            }
            page.sourcesFormOpen = false
            page.dismissSources = nil
        }
    }

    /// Plays a title (continuing where it stopped unless `fromStart`). A second call for the same title while it opens does nothing.
    func cinemaPlay(_ title: CinemaTitle, fromStart: Bool) async {
        guard cinemaOn else { return }
        let page = cinemaPage
        guard page.openingTitleID == nil else { return }
        page.openingTitleID = title.id
        page.focusedTitleID = title.id
        defer { page.openingTitleID = nil }
        _ = await cinema.play(title, fromStart: fromStart)
    }

    /// Plays one entry of a title (another copy, or an episode of a 影视 entry). A second call while a title opens does nothing.
    func cinemaPlayEntry(_ entry: CinemaEntry, in title: CinemaTitle, fromStart: Bool = false) async {
        guard cinemaOn else { return }
        let page = cinemaPage
        guard page.openingTitleID == nil else { return }
        page.openingTitleID = title.id
        page.focusedTitleID = title.id
        defer { page.openingTitleID = nil }
        _ = await cinema.playEntry(entry, in: title, fromStart: fromStart)
    }
}
