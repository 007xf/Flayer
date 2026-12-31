import AppKit
import Foundation

/// The search draft of the page on screen (weak: it lives with the page), so that a reset empties it whoever asks for it.
@MainActor final class CinemaSearchDraft {
    weak var text: FlayerLocal<String>?

    /// Empties the draft, which also ends its pending commit. A word the input method is still composing has not reached the draft
    /// yet: its composition in the page's search field (`window`'s first responder) is thrown away too.
    func clear(in window: NSWindow?) {
        guard let text else { return }
        if let editor = window?.firstResponder as? NSTextView, editor.hasMarkedText(), let field = editor.delegate as? NSTextField,
           (field.placeholderString ?? field.placeholderAttributedString?.string) == FL("搜索影院") {
            editor.inputContext?.discardMarkedText()
            editor.unmarkText()
            editor.string = ""
            field.stringValue = ""
        }
        text.value = ""
    }
}

private let cinemaSearchDraftKey = FlayerSessionSlotKey<CinemaSearchDraft>("cinema.searchDraft")

/// What the window, the menus and the key routing know of the cinema page. They call only these members, never `session.cinema`, so
/// that a switched-off or never-opened cinema is not created by asking about it.
extension FlayerSession {
    var cinemaSearchDraft: CinemaSearchDraft { slots.value(for: cinemaSearchDraftKey, orInsert: { CinemaSearchDraft() }) }

    /// The cinema switch changed. Off: the sources form, the detail layer and the full browse end and the service stops (only when it
    /// was loaded). Sources, lists and tags stay.
    func cinemaFeatureChanged(enabled: Bool) {
        guard !enabled else { return }
        cinemaPageStorage?.dismissSources?()
        exitCinemaFullBrowse()
        cinemaPageStorage?.armedTitleID = nil
        if hasCinemaLoaded {
            cinema.closeDetail()
            cinema.stop()
        }
    }

    var isCinemaFullBrowse: Bool { cinemaPageStorage?.fullBrowse != nil }

    /// Starts full-screen browsing, or ends it. The window goes full screen unless it already is; the sidebar hides. The display mode
    /// preference is not touched.
    func toggleCinemaFullBrowse() {
        guard cinemaOn else { return }
        if isCinemaFullBrowse { exitCinemaFullBrowse(); return }
        let page = cinemaPage
        let restore = CinemaFullBrowseRestore(wasFullscreen: ui.isFullscreen, sidebarWasHidden: ui.navigation.sidebarHidden)
        page.fullBrowse = restore
        ui.navigation.setSidebarHidden(true)
        if !restore.wasFullscreen { onWindowCommand?(.fullscreen(stretch: false)) }
    }

    /// Ends full-screen browsing: the window leaves full screen only if it was not full screen before, and the sidebar comes back only
    /// if it was showing. Does nothing when nothing is being browsed (also after the system left full screen by itself).
    func exitCinemaFullBrowse() {
        guard let page = cinemaPageStorage, let restore = page.fullBrowse else { return }
        if !restore.wasFullscreen && ui.isFullscreen { onWindowCommand?(.fullscreen(stretch: false)) }
        if !restore.sidebarWasHidden { ui.navigation.setSidebarHidden(false) }
        page.fullBrowse = nil
    }

    /// The display mode, read without building the service (the menus check it).
    var cinemaDisplayMode: CinemaDisplayMode {
        if hasCinemaLoaded { return cinema.displayMode }
        return CinemaDisplayMode(rawValue: cinemaPreferences.cinema.defaultDisplayMode) ?? .shelves
    }

    /// Sets the display mode (and with it the preference). Not while browsing full screen, which is always the wall, and not before the
    /// cinema page has built the service.
    func setCinemaDisplayMode(_ mode: CinemaDisplayMode) {
        guard cinemaOn, hasCinemaLoaded, !isCinemaFullBrowse else { return }
        cinema.displayMode = mode
        cinemaPageStorage?.showsGridForJump = false
    }

    /// The mode on screen, by the rules of the header's control; read without building the service (the menu ticks it). Without the
    /// service there is no filter yet.
    var cinemaSelectedMode: CinemaDisplayMode {
        let state = hasCinemaLoaded ? CinemaPageRules.shownState(CinemaFilterState(of: cinema), creatorOn: creatorOn) : CinemaFilterState()
        let displayMode = cinemaDisplayMode
        let grid = CinemaPageRules.showsGrid(mode: displayMode, fullBrowse: isCinemaFullBrowse, state: state,
                                             jumped: cinemaPageStorage?.showsGridForJump == true)
        return CinemaPageRules.selectedMode(showsGrid: grid, displayMode: displayMode)
    }

    /// The two mode actions of the page, which the header's control and 以货架显示 both run.
    func cinemaModeActions(_ cinema: CinemaService, page: CinemaPageState) -> CinemaPageActions {
        var a = CinemaPageActions()
        a.setMode = { [weak self] in self?.setCinemaDisplayMode($0) }
        a.resetFilters = { [weak self] in
            // A word not committed yet would bring the grid back.
            self?.cinemaSearchDraft.clear(in: self?.window)
            cinema.resetFilters()
            page.showsGridForJump = false
            page.openedShelf = nil
        }
        return a
    }

    /// A choice of mode from the menu, by the path of the header's control (the shelves also reset the filters). Not while browsing
    /// full screen, where there is no control, and not before the cinema page has built the service.
    func selectCinemaMode(_ mode: CinemaDisplayMode) {
        guard cinemaOn, hasCinemaLoaded, !isCinemaFullBrowse else { return }
        cinemaModeActions(cinema, page: cinemaPage).selectMode(mode)
    }

    var isCinemaDetailOpen: Bool { cinemaStorage?.selectedTitle != nil }

    func closeCinemaDetail() {
        guard hasCinemaLoaded else { return }
        cinema.closeDetail()
    }

    /// A shelf stands open as a wall of its own: the page has the button back to the shelves then.
    var isCinemaShelfOpen: Bool {
        guard cinemaOn, hasCinemaLoaded else { return false }
        return cinemaPageStorage?.openedShelf != nil || CinemaPageRules.shownState(CinemaFilterState(of: cinema), creatorOn: creatorOn).shelfScope != nil
    }

    /// What that button does.
    func closeCinemaShelf() {
        guard isCinemaShelfOpen else { return }
        cinemaModeActions(cinema, page: cinemaPage).resetFilters()
    }

    /// The second click of a double-click that opened a title's detail layer: plays that title. False when nothing was armed.
    func cinemaPlayForSecondClick(clickCount: Int) -> Bool {
        guard clickCount >= 2, cinemaOn, let page = cinemaPageStorage, let id = page.armedTitleID else { return false }
        page.armedTitleID = nil
        guard hasCinemaLoaded, let title = cinema.snapshot.allTitles.first(where: { $0.id == id }) ?? cinema.selectedTitle.flatMap({ $0.id == id ? $0 : nil })
        else { return false }
        cinema.closeDetail()
        Task { await cinemaPlay(title, fromStart: false) }
        return true
    }

    /// Forgets the armed title of a pending double-click.
    func cinemaDisarm() { cinemaPageStorage?.armedTitleID = nil }

    // MARK: 添加到影院 (spec 4.3)

    func cinemaContains(_ target: CinemaTarget) -> Bool {
        guard cinemaOn else { return false }
        switch target {
        case .vod(let title, _):
            return cinema.isVodTitleInCinema(title.titleKey)
        case .creator(let feed, let item):
            return cinema.isCreatorItemInCinema(feedID: feed.id, itemID: item.id)
        case .localFolder, .remoteFolder:
            return cinemaSource(for: target) != nil
        case .localFile, .remoteFile:
            return !cinemaFileEntries(for: target).isEmpty
        }
    }

    func cinemaAdd(_ target: CinemaTarget) async {
        guard cinemaOn else { return }
        do {
            switch target {
            case .vod(let title, let offer): try await cinema.addVodTitle(title, preferredOffer: offer)
            case .creator(let feed, let item): try await cinema.addCreatorItem(feed: feed, item: item)
            case .localFile(let url): try await cinema.addLocalFile(url)
            case .localFolder(let url): try await cinema.addLocalOrUSBFolder(url)
            case .remoteFile(let driveID, let entry):
                let kind = try await cinemaDriveKind(driveID)
                try await cinema.addRemoteFile(driveID: driveID, kind: kind, entry: entry)
            case .remoteFolder(let driveID, let url, let itemID, let name):
                let kind = try await cinemaDriveKind(driveID)
                try await cinema.addRemoteDriveSource(driveID: driveID, kind: kind, folderURL: url, itemID: itemID, name: name)
            }
            ui.showOSD(FL("已添加到影院"), symbol: "checkmark")
        } catch {
            ui.showOSD(CinemaAddRules.failureText(adding: true, error: error))
        }
    }

    /// Takes the target out after the question has been answered with yes. A video or creator item leaves alone: the local files that
    /// the same title merges with stay. A folder leaves as a source.
    func cinemaRemove(_ target: CinemaTarget) async {
        guard cinemaOn else { return }
        let isSource: Bool
        switch target {
        case .localFolder, .remoteFolder: isSource = true
        default: isSource = false
        }
        guard await cinemaConfirmRemoval(named: cinemaName(of: target), isSource: isSource) else { return }
        do {
            switch target {
            case .localFolder, .remoteFolder:
                guard let source = cinemaSource(for: target) else { throw CinemaError.invalidSource }
                try await cinema.removeSource(id: source.id)
            default:
                for entry in cinemaEntries(for: target) { try await cinema.removeEntry(id: entry.id) }
            }
            ui.showOSD(FL("已从影院移除"), symbol: "checkmark")
        } catch {
            ui.showOSD(CinemaAddRules.failureText(adding: false, error: error))
        }
    }

    /// Adds or removes, whichever the target needs (the button and the menu item).
    func cinemaToggle(_ target: CinemaTarget) async {
        if cinemaContains(target) { await cinemaRemove(target) } else { await cinemaAdd(target) }
    }

    /// The question before anything leaves the cinema: true when the answer is yes.
    func cinemaConfirmRemoval(named name: String, isSource: Bool) async -> Bool {
        await cinemaRemovalConfirmer.confirm(CinemaAddRules.removalPrompt(name: name, isSource: isSource))
    }

    // MARK: Helpers

    private func cinemaDriveKind(_ driveID: String) async throws -> CinemaSourceKind {
        cinema.refreshConnectableDrives()
        guard let kind = cinema.connectableDrives.first(where: { $0.id == driveID })?.kind else { throw CinemaError.sourceUnavailable }
        return kind
    }

    /// The source a folder target stands for.
    private func cinemaSource(for target: CinemaTarget) -> CinemaSource? {
        switch target {
        case .localFolder(let url):
            let path = url.standardizedFileURL.path
            return cinema.sources.first { source in
                guard !source.kind.isRemote else { return false }
                if source.kind == .removableVolume {
                    return (try? CinemaVolumeResolver().resolve(source))?.standardizedFileURL.path == path
                }
                return source.path == path
            }
        case .remoteFolder(let driveID, let url, let itemID, _):
            return cinema.sources.first { source in
                source.kind.isRemote && source.shareID == driveID && source.path == url.absoluteString && (itemID == nil || source.itemID == itemID)
            }
        default:
            return nil
        }
    }

    /// The URL a file target is stored under: the file's own, or the drive's stable form of a remote entry.
    private func cinemaStableURL(for target: CinemaTarget) -> URL? {
        switch target {
        case .localFile(let url): return url.standardizedFileURL
        case .remoteFile(let driveID, let entry): return RemoteDriveRegistry.live.provider(id: driveID)?.stableSource(for: entry).url
        default: return nil
        }
    }

    private func cinemaFileEntries(for target: CinemaTarget) -> [CinemaEntry] {
        guard let url = cinemaStableURL(for: target) else { return [] }
        return cinema.snapshot.allTitles.flatMap(\.entries).filter { entry in
            guard entry.vod == nil, entry.creator == nil, let stable = entry.stableURL else { return false }
            return stable.isFileURL ? stable.standardizedFileURL == url : stable == url
        }
    }

    private func cinemaEntries(for target: CinemaTarget) -> [CinemaEntry] {
        let all = cinema.snapshot.allTitles.flatMap(\.entries)
        switch target {
        case .vod(let title, _): return all.filter { $0.vod?.titleKey == title.titleKey }
        case .creator(let feed, let item): return all.filter { $0.creator?.feedID == feed.id && $0.creator?.itemID == item.id }
        case .localFile, .remoteFile: return cinemaFileEntries(for: target)
        case .localFolder, .remoteFolder: return []
        }
    }

    private func cinemaName(of target: CinemaTarget) -> String {
        switch target {
        case .vod(let title, _): return title.title
        case .creator(_, let item): return item.title
        case .localFile(let url): return url.lastPathComponent
        case .remoteFile(_, let entry): return entry.name
        case .localFolder(let url): return cinemaSource(for: target)?.name ?? url.lastPathComponent
        case .remoteFolder(_, let url, _, let name): return cinemaSource(for: target)?.name ?? name ?? url.lastPathComponent
        }
    }
}

extension CinemaFilterState {
    /// The filter the service holds now.
    @MainActor init(of cinema: CinemaService) {
        self.init(filter: cinema.filter, sourceFilterID: cinema.sourceFilterID, myListOnly: cinema.myListOnly,
                  unwatchedOnly: cinema.unwatchedOnly, shelfScope: cinema.shelfScope)
    }
}
