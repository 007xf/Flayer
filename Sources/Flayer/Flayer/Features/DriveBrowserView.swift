import AppKit
import SwiftUI

/// The network-drive browser (NAS 与媒体库): one view, two hosts. As a page of the main window (nothing plays) it stands on the window's
/// ground: the places as words, and what a folder holds, folders and videos alike, as a grid or a list. The picture of a folder comes onto the
/// ground when the pointer or the keyboard rests on it. Over a playing video it is the panel of the overlay. Both show the same levels: the
/// sources (root), a source or folder, and the add forms. (drive-browser spec 1, 2.1, 2.2, 2.6, 2.7)
struct DriveBrowserView: View {
    let session: FlayerSession
    let host: DriveBrowserHost
    /// The home column around the page host (nil in tests and for the panel host).
    var home: DriveHomeChrome?
    @ObservedObject private var state: NASBrowserState
    @Bindable private var store: FlayerPreferencesStore
    @Environment(\.flayerTextScale) private var textScale
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @StateObject private var filterInput = DriveFilterInput()
    /// Counts the ⌥⌘F presses: the filter field takes focus each time it changes.
    @StateObject private var filterFocus = FlayerLocal(0)
    @FocusState private var focusedItem: URL?
    /// The item an arrow key asked for: a lazy grid has no view to take focus for an item scrolling has not reached, so focus is given when it is built.
    @StateObject private var pendingFocus = FlayerLocal<URL?>(nil)
    @StateObject private var gridWidth = DriveGridWidth()
    /// Whether the cloud hand-off is available on this Mac. Read once when the browser appears: looking it up reads the helper's
    /// bundle and asks LaunchServices, which must not happen on every redraw of the options menu.
    @StateObject private var cloudHandoffAvailable = FlayerLocal(false)
    /// The page host: where it is scrolled to, and the folder whose picture is on the ground.
    @StateObject private var scrollPosition = FlayerLocal(ScrollPosition())
    @StateObject private var scrolled = FlayerLocal(false)
    /// How clear the ground is behind the detail level.
    @StateObject private var detailFocus = FlayerLocal(RoomFocus.clear)
    @StateObject private var ground = FlayerLocal<DriveGround?>(nil)
    @StateObject private var dwell = RoomDwell()
    /// The large picture of the folder that was rested on last, while it is read.
    @StateObject private var groundReading = FlayerLocal<Task<Void, Never>?>(nil)
    @StateObject private var places = DriveItemPlaces()
    @StateObject private var sight = DriveSight()
    /// The words of the sources have the keyboard.
    @FocusState private var wordsFocused: Bool
    @StateObject private var arrival = FlayerLocal<DriveTaker?>(nil)
    @StateObject private var arrivals = FlayerLocal(0)
    /// `focusMoves` when the level changed.
    @StateObject private var departed = FlayerLocal(0)
    @Environment(\.roomFrame) private var windowFrame
    @Environment(\.flayerSnapshot) private var snapshot

    @MainActor init(session: FlayerSession, host: DriveBrowserHost, home: DriveHomeChrome? = nil, state: NASBrowserState? = nil,
                    preferences: FlayerPreferencesStore? = nil) {
        self.session = session
        self.host = host
        self.home = home
        _state = ObservedObject(wrappedValue: state ?? session.driveBrowser)
        _store = Bindable(wrappedValue: preferences ?? .shared)
    }

    @StateObject private var cloudSheet = FlayerLocal<CloudService?>(nil)

    /// An isolated GUI run connects to nothing, unless its browser was seeded with the local sample folder.
    private var isolated: Bool { FlayerUITestEnvironment.requested && !FlayerSnapshotMode.isActive && !FlayerUITestOptions.current.seedsPages }

    /// The switches the picture service obeys; pushed whenever one of them changes.
    private var policy: DrivePicturePolicy {
        DrivePicturePolicy(preferences: store.value, networkMediaOpen: session.isNetworkMediaOpenOrOpening)
    }

    var body: some View {
        Group {
            switch host {
            case .page: pageHost
            case .overlay: overlayHost
            }
        }
        .sheet(item: $cloudSheet.value) { service in
            if let accounts = session.cloudAccounts {
                CloudHubSheet(service: service, accounts: accounts, preferences: store) { state.refreshDrives() }
            }
        }
        .onChange(of: session.cloudAccounts?.accounts) { _, _ in
            guard !isolated, !FlayerSnapshotMode.isActive else { return }
            state.refreshDrives()
        }
        .task { await state.followPictureStatus() }
        .task { await state.followWatchChanges() }
        .task { await state.followLibraryArt() }
        // One question to the library for all that is on this level; the order, the filter and the layout do not ask again.
        .task(id: artInput) { await state.readLibraryArt(artInput) }
        .onAppear {
            state.browserDidAppear()
            state.applyPicturePolicy(policy)
            guard !FlayerUITestEnvironment.requested, !FlayerSnapshotMode.isActive else { return }
            state.refreshVolumes(); state.refreshDrives()
        }
        .onAppear(perform: prepareCinema)
        .onChange(of: policy) { _, new in state.applyPicturePolicy(new) }
        .onAppear { filterInput.attach { state.filter = $0 }; filterInput.sync(state.filter) }
        .onChange(of: focusedItem) { _, new in
            state.hasKeyboardItemFocus = (new != nil)
            if let new { state.setFocusedID(new) }
        }
        .onChange(of: state.filesRevision) { _, _ in pendingFocus.value = nil; arrive() }
        .onChange(of: state.arrangedRevision) { _, _ in pendingFocus.value = nil; arrive() }
        .onChange(of: state.loading) { _, _ in arrive() }
        .onChange(of: state.filter) { _, new in
            pendingFocus.value = nil
            filterInput.sync(new)
        }
        .onChange(of: state.path) { _, _ in
            if state.filter.isEmpty { state.isFilterFieldOpen = false }
        }
        .onChange(of: store.value.driveBrowserShowsSubtitles) { _, new in
            pendingFocus.value = nil
            state.pruneSelection(showsSubtitles: new)
        }
        .onChange(of: store.value.webDAVServers) { _, _ in state.refreshDrives() }
        // Closing the browser abandons a sign-in, empties the decoded picture cache, and ends the picture session (tog:S4).
        .onDisappear { dwell.cancel(); groundReading.value?.cancel(); stopKeepingPlace(); state.endBrowserSession() }
    }

    private var artInput: NASBrowserState.ArtInput { state.artInput(places: state.isRoot ? state.artPlaces(groups.flatMap(\.items)) : []) }

    // MARK: Hosts

    private var pageHost: some View {
        GeometryReader { proxy in
            let showingDetail = state.detail != nil && !isolated
            ZStack(alignment: .top) {
                roomPage(size: proxy.size, covered: showingDetail)
                    .opacity(showingDetail ? 0 : 1)
                    .allowsHitTesting(!showingDetail)
                    .disabled(showingDetail)
                    .accessibilityHidden(showingDetail)

                if let level = state.detail, !isolated {
                    // The detail level names its own film and fills the top row with the back button and the play button.
                    DriveDetailScreen(session: session, state: state, level: level, host: .page, home: home, size: proxy.size, focus: detailFocus)
                        .id(ObjectIdentifier(level.binding))
                        .transition(FlayerMotion.transition(.page, reduceMotion: reduceMotion))
                }
            }
            .animation(FlayerMotion.adaptive(FlayerMotion.page, reduceMotion: reduceMotion), value: state.detail?.entry.id)
            .onChange(of: showingDetail) { _, showing in if !showing { detailFocus.value = .clear } }
        }
    }

    /// A level of the browser, as one page of the room.
    struct LevelKey: Hashable {
        var form: NASBrowserState.Form?
        var place: NASBrowserState.Place?
        var path: [NASBrowserState.Crumb]
    }

    private var levelKey: LevelKey { LevelKey(form: state.form, place: state.selection, path: state.path) }

    /// The list of all sources and the first level of each are one page: the words over them choose as the arrows go along, and would
    /// lose the keyboard if they were built anew for every source.
    private var pageKey: LevelKey { Self.page(of: levelKey) }

    private static func page(of level: LevelKey) -> LevelKey {
        level.form == nil && level.path.count <= 1 ? LevelKey(form: nil, place: nil, path: []) : level
    }

    // MARK: The keyboard from the sources into one and back

    /// The page stays (`pageKey`), so nobody gives the keyboard a new place, and the row that had it is gone with its level. Words that have
    /// it keep it; and whoever clicked did not ask for it.
    private func levelChanged(from old: LevelKey, to new: LevelKey) {
        arrival.value = nil
        departed.value = session.ui.keyboardFocus.focusMoves
        guard Self.page(of: old) == Self.page(of: new), !wordsFocused, session.ui.keyboardFocus.isKeyboardNavigating else { return }
        if state.isRoot {
            let items = groups.flatMap(\.items)
            arrival.value = (items.first { $0.place == old.place } ?? items.first).map { .source($0.id) }
            if arrival.value == nil { wordsFocused = true }
        } else {
            arrival.value = .firstItem
            arrive()
        }
    }

    /// The person did not wait: they type, moved the focus, opened something over the page or took the mouse. Asked before the keyboard is
    /// given to anything; a listing can take many seconds. That the words have the keyboard says nothing by itself: SwiftUI gives it to them
    /// when the line that was pressed is gone.
    private var wentElsewhere: Bool {
        let keys = session.ui.keyboardFocus
        guard keys.isKeyboardNavigating, keys.focusMoves == departed.value, browserIsActive, FlayerDialog.frontDialogWindow == nil else { return true }
        guard let window = session.window else { return false }
        return window.attachedSheet != nil || FlayerInputOwnership.isEditing(in: window)
    }

    /// For good: a later listing of the same level gives the keyboard to nothing either.
    private func giveUpArrival() {
        arrival.value = nil
        pendingFocus.value = nil
    }

    /// The first item of a source takes the keyboard once it is listed; the words over it do where there is none, or none that can.
    private func arrive() {
        guard arrival.value == .firstItem else { return }
        guard !wentElsewhere else { return giveUpArrival() }
        if isLibrary { arrival.value = nil; wordsFocused = true; return }
        let sort = store.value.driveBrowserSort, showsSubtitles = store.value.driveBrowserShowsSubtitles
        if state.visibleEntries(sort: sort, showsSubtitles: showsSubtitles).isEmpty {
            guard !state.loading, !state.isArranging(sort: sort, showsSubtitles: showsSubtitles) else { return }
            arrival.value = nil
            wordsFocused = true
            return
        }
        // Asked again whenever the listing changes, and until the page that left has faded out: its row may still have the keyboard, or take
        // it along.
        arrivals.value += 1
        let asked = arrivals.value
        Task {
            for _ in 0..<DriveArrival.tries {
                guard arrival.value == .firstItem, arrivals.value == asked else { return }
                guard !wentElsewhere else { return giveUpArrival() }
                if focusedItem == nil { focusRemembered(scroll: nil) }
                try? await Task.sleep(for: DriveArrival.pause)
            }
            guard arrival.value == .firstItem, arrivals.value == asked else { return }
            if focusedItem == nil, !wentElsewhere { wordsFocused = true }
            arrival.value = nil
        }
    }

    private func roomPage(size: CGSize, covered: Bool) -> some View {
        let compact = size.width < FlayerMetrics.homeContentBreakpoint
        return VStack(spacing: 0) {
            ScrollViewReader { scroll in
                // Pictures, listings and forms all have the ground out of focus: the end of a long row can be read on any picture, and changing the
                // layout changes nothing behind it. Under the detail level this page names no film; that level does.
                RoomPage(page: pageKey, focus: covered ? detailFocus.value : .soft, subject: covered ? nil : ground.value.map(\.subject), scroll: RoomPageScroll(
                    position: Binding(get: { scrollPosition.value }, set: { scrollPosition.value = $0 }), moved: { offset in
                        let moved = HomeLayout.isScrolled(contentOffsetY: offset)
                        if scrolled.value != moved { scrolled.value = moved }
                    })) { frame in
                    roomLevel(frame: frame, size: size, compact: compact, scroll: scroll)
                        .padding(.bottom, listingBottomPadding)
                }
                .coordinateSpace(.named(HomeWallGeometry.space))
                .modifier(DriveScrollRequests(view: self, scroll: scroll, viewport: size.height))
            }
            .overlay(alignment: .bottom) { selectionBar }
        }
        .modifier(DriveFolderLevel(view: self, compact: compact, isOn: !isolated && !state.isRoot && state.form == nil))
        .onChange(of: levelKey) { old, new in
            stopKeepingPlace()
            levelChanged(from: old, to: new)
            dwell.cancel(); groundReading.value?.cancel()
            places.rects = [:]
            scrollPosition.value = ScrollPosition(edge: .top)
            if snapshot == nil { AccessibilityNotification.LayoutChanged().post() }
            scrolled.value = false
        }
        .roomBar(RoomBarItems(page: home?.page ?? .drives, scrolled: scrolled.value), covered: covered) {
            if let home {
                HomeTopRow(compact: home.layout.compactTopRow, scrolled: scrolled.value, page: home.page, selectPage: home.selectPage,
                           openSearch: { session.ui.overlay = .mediaSearch }, openPalette: { session.ui.overlay = .palette }, openAction: { $0.run(session: session) })
            }
        }
    }

    @ViewBuilder private func roomLevel(frame: RoomLayout.Frame, size: CGSize, compact: Bool, scroll: FlayerScrollProxy) -> some View {
        let rest = max(size.height - RoomMetrics.pageTop - FlayerMetrics.homeBottomInset, 0)
        if isolated {
            FlayerEmptyState(symbol: "server.rack", title: FL("GUI 隔离验收不连接网络共享或媒体服务器"), message: FL("此环境不访问局域网、钥匙串或已挂载的网络卷。"))
                .frame(maxWidth: .infinity).frame(height: rest)
        } else if state.isRoot, groups.isEmpty {
            VStack(alignment: .leading, spacing: FlayerSpace.lg) {
                HStack(alignment: .center, spacing: FlayerSpace.md) {
                    Text(FL("NAS 与媒体库")).flayerFont(.roomPage).foregroundStyle(FlayerPalette.textPrimary).accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                    trailing(compact: compact)
                }
                if showsBrowserOnlineNotice { onlinePosterNotice }
                NASRootEmpty(addServer: { state.form = .server }, addShare: { state.form = .share })
                    .frame(maxWidth: .infinity).frame(height: max(rest - RoomMetrics.rowGroupHead - FlayerSpace.lg, 0))
            }
        } else {
            VStack(alignment: .leading, spacing: 0) {
                roomHeader(compact: compact, width: frame.innerWidth)
                // Only what is under the words changes from source to source (`pageKey`).
                ZStack(alignment: .topLeading) {
                    VStack(alignment: .leading, spacing: FlayerSpace.md) {
                        if state.form != nil {
                            form.frame(maxWidth: formColumnWidth, alignment: .leading)
                        } else if state.isRoot {
                            if showsBrowserOnlineNotice { onlinePosterNotice }
                            sourceWall(frame: frame, scroll: scroll, viewport: size.height)
                        } else {
                            Group { notices }.frame(maxWidth: RoomMetrics.lineWidth, alignment: .leading)
                            if isLibrary {
                                libraryGrid(innerWidth: frame.innerWidth, frame: frame)
                            } else if state.driveIssue == nil, state.error == nil {
                                // The header takes about its own height again off what is left for a state that fills the page.
                                listing(compact: compact, margin: 0, scroll: scroll, viewportSize: CGSize(width: frame.innerWidth, height: max(rest - RoomMetrics.pageTop, 0)))
                            }
                        }
                    }
                    .padding(.top, RoomMetrics.wordsBodyGap)
                    .id(levelKey)
                    .transition(FlayerMotion.transition(.page, reduceMotion: reduceMotion))
                }
                .animation(FlayerMotion.adaptive(FlayerMotion.page, reduceMotion: reduceMotion), value: levelKey)
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }

    // MARK: Header of the page

    /// The sources that can be opened at once stand in one line, behind the word for all of them; a share that is not connected is only in
    /// the list, because the arrows of a line of words choose as they go.
    private func sourceWords(_ items: [DriveSourceItem]) -> [RoomWord<NASBrowserState.Place?>] {
        [RoomWord(id: nil, title: FL("全部"))] + items.filter { $0.status != .needsConnect || $0.place == state.selection }.map { RoomWord(id: $0.place, title: $0.title) }
    }

    /// At a source: every source in words, and what this one is. Further in: the way back, then the path, then the folder's name. The first row
    /// is as high beside the words as beside the button, and the switch is the last thing in it, so that it never moves.
    private func roomHeader(compact: Bool, width: CGFloat) -> some View {
        let items = groups.flatMap(\.items), current = items.first { $0.place == state.selection }
        let isPlace = state.form == nil && state.path.count <= 1
        return VStack(alignment: .leading, spacing: RoomMetrics.pageTitleGap) {
            HStack(alignment: .center, spacing: FlayerSpace.md) {
                if compact, state.isFilterFieldOpen, showsFilter {
                    // The words with the other sources are gone while one types; the way out is not. The options wait until the field is closed.
                    backPill(cap: width * DriveHeadGeometry.backShareBesideField)
                    openFilter
                } else {
                    if isPlace {
                        RoomWords(items: sourceWords(items), selection: Binding(get: { state.selection }, set: { place in
                            if let item = items.first(where: { $0.place == place }) { open(item) } else { state.goRoot() }
                        }), label: FL("来源", context: "cinema"))
                        .focused($wordsFocused)
                        // Where a source holds nothing to stand on the words have the keyboard, and the window leaves the key to them.
                        .onKeyPress(keys: KeyEquivalent.backspaces, phases: .down) { press in
                            guard press.modifiers.isEmpty, !state.isRoot else { return .ignored }
                            return perform(.backspace) ? .handled : .ignored
                        }
                    } else {
                        backPill(cap: width * HomeBackBarGeometry.stickyShare)
                    }
                    Spacer(minLength: 0)
                    trailing(compact: compact)
                }
            }
            .frame(minHeight: RoomMetrics.topBarHeight)
            if !isPlace {
                pathLine
                Text(FlayerDisplayText.displayName(headerTitle)).flayerFont(.roomPage).foregroundStyle(FlayerPalette.textPrimary)
                    .lineLimit(2).truncationMode(.middle).fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .help(FlayerDisplayText.displayName(state.levelTitle))
                    .padding(.top, FlayerSpace.sm)
            }
            if state.isRoot {
                caption(FL("选择一个来源")).flayerLayoutProbe("drive.header.rootSubtitle")
            } else if state.form == nil {
                HStack(spacing: FlayerSpace.gap) {
                    if isPlace, let current { caption(sourceFact(current)) }
                    if showsFilter {
                        if isPlace, current != nil, hasSummary { caption("·").accessibilityHidden(true) }
                        summaryLine
                    }
                }
                footnote { caption($0).fixedSize(horizontal: false, vertical: true) }
            }
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text).flayerFont(.roomCaption).monospacedDigit().foregroundStyle(FlayerPalette.textSecondary)
    }

    private var hasSummary: Bool {
        state.loading || state.summary(of: state.visibleEntries(sort: store.value.driveBrowserSort, showsSubtitles: store.value.driveBrowserShowsSubtitles)).text != nil
    }

    /// 网盘 · 可以浏览.
    private func sourceFact(_ item: DriveSourceItem) -> String {
        kindText(item) + " · " + item.statusText
    }

    private func kindText(_ item: DriveSourceItem) -> String {
        guard case .server(let id) = item.place else { return item.kindText(server: nil) }
        return item.kindText(server: store.value.mediaServers.first { $0.id == id }?.kind)
    }

    private func backPill(cap: CGFloat) -> some View {
        FlayerWidthCap(cap: cap) { folderBackButton }
            .flayerLayoutProbe("drive.header.back")
            .help(folderBackLabel)
            .accessibilityLabel(folderBackLabel)
    }

    // MARK: The wall of the sources

    private func sourceWall(frame: RoomLayout.Frame, scroll: FlayerScrollProxy, viewport: CGFloat) -> some View {
        let wall = frame.sourceWall(textScale: textScale)
        let sources = groups.flatMap(\.items).map { item in
            DriveSourceWall.Source(item: item, kind: kindText(item), picture: state.sourcePictures[item.id], open: { open(item) },
                                   manage: manageAction(for: item), disconnect: disconnectAction(for: item))
        }
        return DriveSourceWall(sources: sources, columns: wall.columns, tileWidth: wall.width, gap: frame.pictureGap, arriving: arrival.value?.source,
                               mayTake: { !wentElsewhere }) { [arrival] in arrival.value = nil }
            .environment(\.homeWallScroll, HomeWallScroll(viewportHeight: viewport, scrollTo: { id, anchor in
                withAnimation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion)) { scroll.scrollTo(id, anchor: anchor) }
            }))
    }

    private var overlayHost: some View {
        GeometryReader { proxy in
            let size = DriveBrowserOverlaySize.size(in: proxy.size, inset: FlayerSpace.xl)
            let showingDetail = state.detail != nil && !isolated
            ZStack {
                chrome(compact: size.width < FlayerMetrics.homeContentBreakpoint, margin: FlayerSpace.lg, width: size.width)
                    .opacity(showingDetail ? 0 : 1)
                    .allowsHitTesting(!showingDetail)
                    .disabled(showingDetail)
                    .accessibilityHidden(showingDetail)

                if let level = state.detail, !isolated {
                    DriveDetailScreen(session: session, state: state, level: level, host: .overlay, home: nil, size: size).id(ObjectIdentifier(level.binding))
                }
            }
            .modifier(DriveBrowserPanelFrame(size: size))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder private func chrome(compact: Bool, margin: CGFloat, width: CGFloat) -> some View {
        if isolated {
            FlayerEmptyState(symbol: "server.rack", title: FL("GUI 隔离验收不连接网络共享或媒体服务器"),
                             message: FL("此环境不访问局域网、钥匙串或已挂载的网络卷。"))
                .frame(maxHeight: .infinity)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                header(compact: compact, margin: margin, width: width)
                Divider().overlay(FlayerPalette.hairline)
                levelContent(compact: compact, margin: margin)
            }
        }
    }

    // MARK: Header (2.1, 2.2)

    var folderBackLabel: String { FL("返回 \(verbatim: state.parentTitle)") }

    var folderBackButton: FlayerPillButton {
        FlayerPillButton(title: state.parentTitle, symbol: "chevron.left", style: .secondary, size: .compact, truncationMode: .middle) { state.goUp() }
    }

    private func header(compact: Bool, margin: CGFloat, width: CGFloat) -> some View {
        HStack(alignment: .top, spacing: FlayerSpace.md) {
            if !state.isRoot {
                backPill(cap: max(0, width - 2 * margin) * HomeBackBarGeometry.stickyShare)
            }
            if compact, state.isFilterFieldOpen, showsFilter {
                openFilter
            } else {
                titleBlock.frame(maxWidth: .infinity, alignment: .leading)
                trailing(compact: compact)
            }
        }
        .padding(.horizontal, margin)
        .padding(.vertical, FlayerSpace.md)
        .onChange(of: compact) { _, isCompact in
            if !isCompact, state.isFilterFieldOpen { state.isFilterFieldOpen = false }
        }
    }

    /// The layout switch belongs to every listing, whatever has become of it: not to the root, a form or a media server's poster grid.
    private var showsSwitch: Bool { !state.isRoot && state.form == nil && !isLibrary }

    /// The filter needs something to filter.
    private var showsFilter: Bool { showsSwitch && state.driveIssue == nil && state.error == nil }

    private var isLibrary: Bool {
        if case .library = state.path.last?.target { return true }
        return false
    }

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
            Text(FlayerDisplayText.displayName(headerTitle)).flayerFont(.sectionTitle).foregroundStyle(FlayerPalette.textPrimary)
                .lineLimit(1).truncationMode(.middle)
                .accessibilityAddTraits(.isHeader)
                .help(state.isRoot ? "" : FlayerDisplayText.displayName(state.levelTitle))
            if state.isRoot {
                if !groups.isEmpty {
                    Text(FL("选择一个来源")).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
                        .flayerLayoutProbe("drive.header.rootSubtitle")
                }
            } else {
                pathLine
                if showsFilter { summaryLine }
            }
        }
    }

    /// The folder's name; a folder the parser takes for a season of a series reads `系列名 · 第 N 季` (the real name stays in the breadcrumb).
    private var headerTitle: String {
        if state.isRoot { return FL("NAS 与媒体库") }
        guard state.form == nil, showsFilter, let last = state.path.last, state.path.count >= 2 else { return state.levelTitle }
        let parsed = MediaTitleParser.parse(name: last.title, isFolder: true, parents: Array(state.path.dropFirst().dropLast().map(\.title)))
        guard let season = parsed.season, !parsed.title.isEmpty, parsed.episode == nil else { return state.levelTitle }
        return FL("\(verbatim: parsed.title) · 第 \(season) 季")
    }

    private var pathLine: some View {
        let form = state.form.map { NASBrowserState.formTitle($0, draft: state.webDAVDraft) }
        return DrivePathLine(items: DriveCrumbs.items(rootTitle: FL("NAS 与媒体库"), path: state.levelTitles, formTitle: form, compact: false),
                             style: host == .page ? .roomButton : .cardCaption, go: go(to:))
            .flayerLayoutProbe("drive.header.breadcrumb")
    }

    private func go(to level: Int) {
        if level < 0 { state.goRoot() } else { state.navigate(to: level) }
    }

    /// `24 个视频 · 已看 3 个 · 1 个看到一半`, or `正在列出…` with a spinner while the first listing runs.
    @ViewBuilder private var summaryLine: some View {
        let entries = state.visibleEntries(sort: store.value.driveBrowserSort, showsSubtitles: store.value.driveBrowserShowsSubtitles)
        HStack(spacing: FlayerSpace.gap) {
            if state.loading, state.files.isEmpty {
                Text(FL("正在列出…")).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
            } else if let text = state.summary(of: entries).text {
                Text(text).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1)
            }
            if state.loading { ProgressView().controlSize(.small) }
        }
        .frame(minHeight: FlayerMetrics.chipHeight - FlayerSpace.sm)
    }

    @ViewBuilder private func trailing(compact: Bool) -> some View {
        HStack(spacing: FlayerSpace.sm) {
            if state.isRoot {
                addMenu
            } else if state.form == nil {
                if showsFilter {
                    if compact {
                        FlayerIconButton(symbol: "line.3.horizontal.decrease", label: FL("筛选"), size: FlayerMetrics.rowButton, isOn: !state.filter.isEmpty) { state.isFilterFieldOpen = true }
                    } else {
                        filterField(width: 180, compact: false)
                    }
                }
                optionsMenu.flayerLayoutProbe("drive.header.options")
                if showsSwitch { layoutSwitch }
            }
            if host == .overlay {
                FlayerIconButton(symbol: "xmark", label: FL("关闭", context: "close"), size: FlayerMetrics.rowButton) { session.ui.overlay = .none }
            }
        }
        .frame(height: FlayerMetrics.compactFieldHeight, alignment: .center)
        .flayerLayoutProbe("drive.header.actions")
    }

    private func filterField(width: CGFloat?, compact: Bool) -> some View {
        FlayerField(placeholder: FL("筛选"), text: Binding(get: { filterInput.text }, set: { filterInput.edit($0) }), style: .search,
                    symbol: "line.3.horizontal.decrease", autofocus: compact, minHeight: FlayerMetrics.compactFieldHeight, focusRequest: filterFocus.value)
            .frame(width: width)
            .onKeyPress(.escape) {
                guard !FlayerInputOwnership.composingForCurrentEvent else { return .ignored }
                guard !filterInput.text.isEmpty || state.isFilterFieldOpen else { return .ignored }
                state.filter = ""; filterInput.sync(""); state.isFilterFieldOpen = false
                return .handled
            }
    }

    /// The field of a narrow window in the place of everything else but the way out, and the switch where it always is.
    @ViewBuilder private var openFilter: some View {
        filterField(width: nil, compact: true).flayerLayoutProbe("drive.header.filter")
        FlayerIconButton(symbol: "xmark", label: FL("清除筛选"), size: FlayerMetrics.rowButton) { state.filter = ""; state.isFilterFieldOpen = false }
        layoutSwitch
    }

    /// On the page a switch of glass; in the panel the tray, whose chosen half is raised.
    private var layoutSwitch: some View {
        Group {
            if host == .page {
                RoomLayoutSwitch(selection: $store.value.driveBrowserLayout,
                                 choices: [RoomLayoutChoice(value: DriveBrowserLayout.grid, title: FL("网格"), symbol: "square.grid.2x2.fill", key: "⌘1"),
                                           RoomLayoutChoice(value: DriveBrowserLayout.list, title: FL("列表"), symbol: "list.bullet", key: "⌘2")],
                                 label: FL("显示方式"))
            } else {
                FlayerSegmented(selection: $store.value.driveBrowserLayout,
                                items: [FlayerSegmentItem(value: DriveBrowserLayout.grid, title: FL("网格"), symbol: "square.grid.2x2"),
                                        FlayerSegmentItem(value: DriveBrowserLayout.list, title: FL("列表"), symbol: "list.bullet")],
                                compact: true)
            }
        }
        .fixedSize()
        .flayerLayoutProbe("drive.header.layout")
    }

    // MARK: Menus

    /// `添加…`: the three forms and PikPak, each opening as the next level of the page.
    private var addMenu: some View {
        Menu {
            Button(FL("添加 SMB 共享…")) { state.form = .share }
            Button(FL("添加 WebDAV 服务器…")) { state.openWebDAVForm() }
            if !store.value.webDAVServers.contains(where: \.isPikPak) {
                Button(FL("添加 PikPak…")) { state.openWebDAVForm(pikPak: true) }
            }
            if session.cloudAccounts != nil {
                ForEach(CloudHubRouting.addMenuServices) { service in
                    Button(service.productName + "…") { cloudSheet.value = service }
                }
            }
            Button(FL("添加 Jellyfin / Emby 服务器…")) { state.form = .server }
        } label: {
            HStack(spacing: FlayerMetrics.capsuleGap) {
                Image(systemName: "plus").font(.flayerGlyph(FlayerMetrics.capsuleGlyph, weight: .semibold)).accessibilityHidden(true)
                Text(FL("添加…")).flayerFont(.cardCaption, emphasized: true).lineLimit(1)
            }
            .foregroundStyle(FlayerPalette.textPrimary)
            .padding(.horizontal, FlayerMetrics.chipPadding)
            .frame(minHeight: FlayerMetrics.chipHeight)
            .background(Capsule().fill(FlayerPalette.selectedFill))
            .contentShape(Capsule())
        }
        .menuStyle(.button).menuIndicator(.hidden)
        .buttonStyle(FlayerPressStyle(focusShape: .capsule)).focusEffectDisabled()
        .fixedSize()
        .flayerLayoutProbe("drive.header.add")
        .accessibilityLabel(FL("添加…"))
    }

    private var currentDriveID: String? { state.currentFolderRef?.source.driveID }

    /// Whether this folder is the one cloud downloads land in; nil when the entry is not offered (a level that lists no files, a folder
    /// that is not on a remote drive, or no cloud hand-off on this Mac).
    private var watchesDownloads: Bool? {
        guard showsFilter, let folder = state.currentFolderRef, let chosen = HandoffCloudFolder(folder), cloudHandoffAvailable.value else { return nil }
        return store.value.handoffCloudWatchFolder == chosen
    }

    /// `更多选项`: sort, the subtitle and picture switches, marking a whole folder, refresh (the entries are `DriveMenus.options`).
    private var optionsMenu: some View {
        let entries = DriveMenus.options(showsListingControls: showsFilter, sort: store.value.driveBrowserSort, showsSubtitles: store.value.driveBrowserShowsSubtitles,
                                         frameReadingDrive: currentDriveID.map { store.value.driveFrameReading[$0] ?? true }, hasFailedPictures: state.hasFailedPicturesToRetry,
                                         historyOn: store.value.persistHistory, watchesDownloads: watchesDownloads)
        return Menu {
            DriveMenuList(entries: entries) { runOption($0) }
            if state.path.count <= 1, let item = groups.flatMap(\.items).first(where: { $0.place == state.selection }) {
                let manage = manageAction(for: item), disconnect = disconnectAction(for: item)
                if manage != nil || disconnect != nil { Divider() }
                if let disconnect { Button(FL("断开"), action: disconnect) }
                if let manage { Button(FL("在设置中管理…"), action: manage) }
            }
        } label: {
            Image(systemName: "ellipsis.circle").font(.flayerGlyph(FlayerMetrics.rowButton * 0.46, weight: .semibold))
                .foregroundStyle(FlayerPalette.textPrimary)
                .frame(width: FlayerMetrics.rowButton, height: FlayerMetrics.rowButton)
                .contentShape(Circle())
        }
        // The button style, not the borderless one: that one paints a custom label in the accent colour.
        .menuStyle(.button).menuIndicator(.hidden)
        .buttonStyle(FlayerPressStyle(focusShape: .circle)).focusEffectDisabled()
        .fixedSize()
        .onAppear { cloudHandoffAvailable.value = session.handoff.cloudAvailable }
        .help(FL("更多选项"))
        .accessibilityLabel(FL("更多选项"))
    }

    private func runOption(_ action: DriveMenuAction) {
        switch action {
        case .sortField(let field): store.value.driveBrowserSort.field = field
        case .sortOrder(let ascending): store.value.driveBrowserSort.ascending = ascending
        case .toggleSubtitles: store.value.driveBrowserShowsSubtitles.toggle()
        case .toggleFrameReading:
            if let id = currentDriveID { store.value.driveFrameReading[id] = !(store.value.driveFrameReading[id] ?? true) }
        case .readPicturesAgain: state.readFailedPicturesAgain()
        case .markFolder(let watched): state.markFolder(watched: watched)
        case .watchForDownloads:
            guard let folder = state.currentFolderRef else { break }
            session.handoffArrivals.setCloudFolder(watchesDownloads == true ? nil : folder)
        case .refresh: state.reload()
        default: break
        }
    }

    // MARK: Level content

    @ViewBuilder private func levelContent(compact: Bool, margin: CGFloat) -> some View {
        if state.form != nil {
            FlayerCenteredColumn(maxWidth: formColumnWidth + margin * 2, padding: 0, alignment: .topLeading) {
                form
                    .padding(.horizontal, margin)
                    .padding(.top, FlayerSpace.md)
                    .padding(.bottom, FlayerSpace.lg)
            }
        } else if state.isRoot {
            rootContent(margin: margin)
        } else {
            folderContent(compact: compact, margin: margin)
        }
    }

    @ViewBuilder private var form: some View {
        switch state.form {
        case .server?: NASAddServerForm(state: state, store: store, showsTitle: false)
        case .share?: NASAddShareForm(state: state, store: store, showsTitle: false)
        case .webdav?: NASAddWebDAVForm(state: state, store: store, draft: state.webDAVDraft, showsTitle: false).id(state.webDAVDraft)
        case nil: EmptyView()
        }
    }

    private var formColumnWidth: CGFloat {
        let placeholders = [FL("服务器地址，例如 https://dav.example.com/dav"), FL("用户名（匿名服务器留空）"), FL("服务器地址，例如 http://nas.local:8096"),
                            FL("共享地址，例如 smb://nas.local/影片"), FL("WebDAV 用户名")]
        return NASBrowserView.formColumnWidth(placeholders: placeholders, sidebarWidth: 0, textScale: textScale)
    }

    // MARK: Root (2.1)

    private var groups: [DriveSourceGroup] {
        DriveSourceCatalog.groups(driveRows: state.driveRows, shares: store.value.smbShares, mountedShares: Set(state.mountedShares.keys),
                                  volumes: state.volumes, servers: store.value.mediaServers)
    }

    private var showsBrowserOnlineNotice: Bool {
        DriveFolderNotices.showsOnlineNotice(showsOnlinePosterNotice: store.showsOnlinePosterNotice, persistHistory: store.value.persistHistory)
    }

    /// The root of the panel; the page has `roomLevel`.
    private func rootContent(margin: CGFloat) -> some View {
        GeometryReader { viewport in
            ScrollViewReader { scroll in
                FlayerScrollView {
                    VStack(alignment: .leading, spacing: FlayerSpace.lg) {
                        if showsBrowserOnlineNotice { onlinePosterNotice }
                        if groups.isEmpty {
                            Spacer(minLength: 0)
                            NASRootEmpty(addServer: { state.form = .server }, addShare: { state.form = .share })
                            Spacer(minLength: 0)
                        } else {
                            sourceWall(frame: panelFrame(size: viewport.size, margin: margin), scroll: scroll, viewport: viewport.size.height)
                        }
                    }
                    .padding(.horizontal, margin)
                    .padding(.vertical, FlayerSpace.md)
                    .frame(maxWidth: .infinity, minHeight: groups.isEmpty ? viewport.size.height : nil, alignment: .topLeading)
                }
                .coordinateSpace(.named(HomeWallGeometry.space))
            }
        }
    }

    /// The measures of a page on the panel's own margins, so that the wall ends as far from the right edge as it begins from the left.
    private func panelFrame(size: CGSize, margin: CGFloat) -> RoomLayout.Frame {
        var frame = RoomLayout.frame(windowSize: size, sidebarHidden: true)
        frame.lead = margin
        frame.margin = margin
        return frame
    }

    private func open(_ item: DriveSourceItem) {
        switch item.place {
        case .drive(let id): state.selectDrive(id)
        case .volume(let url): state.selectVolume(url)
        case .share(let id): if let share = store.value.smbShares.first(where: { $0.id == id }) { state.connect(share) }
        case .server(let id): if let account = store.value.mediaServers.first(where: { $0.id == id }) { state.selectServer(account) }
        }
    }

    private func manageAction(for item: DriveSourceItem) -> (() -> Void)? {
        switch item.kind {
        case .server: return { session.onShowSettings?(.network) }
        case .drive:
            if case .drive(let id) = item.place, let account = CloudHubRouting.account(forDrive: id, in: session.cloudAccounts?.accounts ?? []) { return { cloudSheet.value = account.service } }
            return item.place == .drive("quarkfs") ? nil : { session.onShowSettings?(.network) }
        case .share, .volume: return nil
        }
    }

    private func disconnectAction(for item: DriveSourceItem) -> (() -> Void)? {
        guard item.kind == .share, case .share(let id) = item.place, state.mountedShares[id] != nil,
              let share = store.value.smbShares.first(where: { $0.id == id }) else { return nil }
        return { state.disconnect(share) }
    }

    // MARK: Folder level (2.6, 2.7)

    static func openFailure(session: FlayerSession, host: DriveBrowserHost) -> FlayerError? {
        session.openFailure ?? (host == .overlay ? session.currentError : nil)
    }

    private var openFailure: FlayerError? { Self.openFailure(session: session, host: host) }

    private var showsSelectionBar: Bool { !state.itemSelection.isEmpty && !isLibrary }

    private var listingBottomPadding: CGFloat {
        let base = host == .page ? FlayerMetrics.homeBottomInset : FlayerSpace.lg
        return showsSelectionBar ? base + 44 + FlayerSpace.lg * 2 : base
    }

    private func folderContent(compact: Bool, margin: CGFloat) -> some View {
        VStack(spacing: 0) {
            GeometryReader { viewport in
                ScrollViewReader { proxy in
                    FlayerScrollView {
                        VStack(alignment: .leading, spacing: FlayerSpace.md) {
                            notices
                            if isLibrary {
                                libraryGrid(innerWidth: max(1, viewport.size.width - 2 * margin))
                            } else if state.driveIssue == nil, state.error == nil {
                                listing(compact: compact, margin: margin, scroll: proxy, viewportSize: viewport.size)
                            }
                        }
                        .padding(.horizontal, margin)
                        .padding(.top, FlayerSpace.md)
                        .padding(.bottom, listingBottomPadding)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                    .modifier(DriveScrollRequests(view: self, scroll: proxy, viewport: viewport.size.height))
                }
            }
            .overlay(alignment: .bottom) { selectionBar }
            pinnedFootnote(margin: margin)
        }
        .modifier(DriveFolderLevel(view: self, compact: compact, isOn: true))
    }

    /// What a folder's level needs in both hosts: its keys, the animations of what comes and goes, and the arranging of a large listing.
    private struct DriveFolderLevel: ViewModifier {
        let view: DriveBrowserView
        let compact: Bool
        let isOn: Bool

        @ViewBuilder func body(content: Content) -> some View {
            let sort = view.store.value.driveBrowserSort, showsSubtitles = view.store.value.driveBrowserShowsSubtitles
            content
                .background { if isOn, view.browserIsActive { view.levelKeys(compact: compact) } }
                .animation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: view.reduceMotion), value: view.state.itemSelection.isEmpty)
                .animation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: view.reduceMotion), value: view.openFailure != nil)
                // A large folder is sorted and filtered on a background task whenever its inputs change (spec 8).
                .task(id: view.state.arrangementInput(sort: sort, showsSubtitles: showsSubtitles)) {
                    guard isOn else { return }
                    await view.state.arrange(sort: sort, showsSubtitles: showsSubtitles)
                }
        }
    }

    /// The items the model asks to be shown: the first one after a level opened by the keyboard, the last one after a detail page closed.
    private struct DriveScrollRequests: ViewModifier {
        let view: DriveBrowserView
        let scroll: FlayerScrollProxy
        let viewport: CGFloat

        func body(content: Content) -> some View {
            content
                .task(id: view.state.snapshotScrollTarget) {
                    // Offscreen pictures only: a folder of thousands is photographed in the middle.
                    guard FlayerSnapshotMode.isActive, let target = view.state.snapshotScrollTarget else { return }
                    try? await Task.sleep(for: .milliseconds(400))
                    scroll.scrollTo(target, anchor: view.host == .page ? UnitPoint(x: 0, y: RoomMetrics.pageTop / max(viewport, 1)) : .top)
                }
                .onChange(of: view.state.focusStartRequest) { _, _ in
                    guard view.state.detail == nil, !view.state.isRoot, view.state.form == nil else { return }
                    view.focusRemembered(scroll: scroll)
                }
                .onChange(of: view.state.detail?.entry.id) { old, new in
                    guard old != nil, new == nil, view.session.ui.keyboardFocus.isKeyboardNavigating else { return }
                    view.focusRemembered(scroll: nil)
                }
                .onChange(of: view.store.value.driveBrowserLayout) { _, _ in view.keepPlace(scroll: scroll) }
                .onAppear { view.places.viewport = viewport }
                .onChange(of: viewport) { _, height in view.places.viewport = height }
        }
    }

    /// Gives the focus to the item that had it last, or the first one.
    private func focusRemembered(scroll: FlayerScrollProxy?) {
        let entries = state.visibleEntries(sort: store.value.driveBrowserSort, showsSubtitles: store.value.driveBrowserShowsSubtitles)
        guard let index = DriveKeyboard.startIndex(rememberedID: state.focusedID, in: entries.map(\.id)) else { return }
        let id = entries[index].id
        pendingFocus.value = id
        if let scroll { reveal(id, scroll: scroll) }
        focusedItem = id
    }

    /// Grid and list change places: the item that had the keyboard keeps it and is brought into sight. Its tile is only there once the new
    /// layout is built, and the old one lets go of the keyboard when it is gone, so this asks until the item has kept it for a moment. An arrow
    /// goes on from the item and is followed; whoever has gone elsewhere is left alone.
    private func keepPlace(scroll: FlayerScrollProxy) {
        let from = places.kept
        stopKeepingPlace()
        guard state.detail == nil, let id = from ?? focusedItem ?? (state.hasKeyboardItemFocus ? state.focusedID : nil) else { return }
        let keys = session.ui.keyboardFocus, moves = keys.focusMoves, level = levelKey, asked = filterFocus.value
        places.kept = id
        pendingFocus.value = id
        places.keeping = Task {
            var turns = 0
            // Quickly until it has the keyboard, so that an arrow pressed right after finds it there; then at rest.
            let quick = DriveArrival.pause / 4
            for attempt in 0..<(DriveArrival.tries * 4) where turns < 3 {
                try? await Task.sleep(for: turns == 0 ? quick : DriveArrival.pause)
                guard !Task.isCancelled, let id = places.kept else { return }
                let isEditing = session.window.map { $0.attachedSheet != nil || FlayerInputOwnership.isEditing(in: $0) } ?? false
                guard keys.focusMoves == moves, filterFocus.value == asked, levelKey == level, browserIsActive, !isEditing, FlayerDialog.frontDialogWindow == nil,
                      focusedItem == nil || focusedItem == id else { return stopKeepingPlace() }
                if focusedItem == id {
                    turns += 1
                    // Once more when it has the keyboard: the places of a lazy listing are guesses until it is built. Then the wheel is free.
                    if turns == 1 { reveal(id, scroll: scroll) }
                } else {
                    turns = 0
                    pendingFocus.value = id
                    if attempt % 4 == 0 { reveal(id, scroll: scroll) }
                    focusedItem = id
                }
            }
            stopKeepingPlace()
        }
    }

    private func stopKeepingPlace() {
        places.keeping?.cancel()
        if let id = places.kept, pendingFocus.value == id { pendingFocus.value = nil }
        places.keeping = nil
        places.kept = nil
    }

    /// Brings an item into sight. On the page it must also clear the top row, which lies over the scrolling content.
    private func reveal(_ id: URL, scroll: FlayerScrollProxy) {
        withAnimation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion)) {
            guard host == .page, let rect = places.rects[id] else { return scroll.scrollTo(id) }
            if let anchor = RoomRowRest.anchor(for: rect, viewport: places.viewport) { scroll.scrollTo(id, anchor: anchor) }
        }
    }

    /// True while this browser host's folder/root chrome owns shortcuts (not covered by detail level or another overlay).
    private var browserIsActive: Bool {
        state.detail == nil && (host == .page ? session.ui.overlay == .none : session.ui.overlay == .nasBrowser)
    }

    /// Keys of the level that need no focused item: up one level (⌘[, ⌘↑), the filter (⌥⌘F), and Esc while there is something to clear (a filter, a
    /// selection; with neither the key goes on to the window, which closes the panel).
    @ViewBuilder private func levelKeys(compact: Bool) -> some View {
        Group {
            if !state.isRoot {
                Button("") { _ = perform(.commandBracket) }.keyboardShortcut("[", modifiers: .command)
                Button("") { _ = perform(.commandUp) }.keyboardShortcut(.upArrow, modifiers: .command)
            }
            if showsFilter {
                Button("") { _ = perform(.optionCommandF, compact: compact) }.keyboardShortcut("f", modifiers: [.command, .option])
            }
            if !state.filter.isEmpty || state.isFilterFieldOpen || !state.itemSelection.isEmpty {
                Button("") { _ = perform(.escape) }.keyboardShortcut(.cancelAction)
            }
        }
        .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
    }

    /// Runs a key of the browser through the rules of `DriveKeyboard`; true when the browser took the key.
    @discardableResult private func perform(_ chord: DriveKeyboard.Chord, on item: DriveItemData? = nil, in entries: [NetworkShareEntry] = [], compact: Bool = false) -> Bool {
        guard !FlayerInputOwnership.composingForCurrentEvent else { return false }
        let effect = DriveKeyboard.effect(of: chord, focused: item?.kind, filter: state.filter, hasSelection: !state.itemSelection.isEmpty, host: host)
        switch effect {
        case .openFocused, .playFocused:
            guard let item else { return false }
            state.click(item.entry, command: false, shift: false, clickCount: effect == .playFocused ? 2 : 1, in: entries, mediaIsOpen: session.filmIsHere)
        case .goUp: state.goUp()
        case .focusFilter:
            guard showsFilter else { return false }
            if compact { state.isFilterFieldOpen = true }
            filterFocus.value += 1
        case .clearFilter: state.filter = ""; filterInput.sync(""); state.isFilterFieldOpen = false
        case .clearSelection: state.clearSelection()
        case .closeOverlay, .nothing:
            if chord == .escape, state.isFilterFieldOpen { state.isFilterFieldOpen = false; return true }
            return false
        }
        return true
    }

    /// The bar over the bottom of the page while something is selected (spec 2.5). It slides up (a fade with Reduce Motion).
    @ViewBuilder private var selectionBar: some View {
        let entries = state.visibleEntries(sort: store.value.driveBrowserSort, showsSubtitles: store.value.driveBrowserShowsSubtitles)
        if !state.itemSelection.isEmpty, !isLibrary {
            DriveSelectionBar(count: state.itemSelection.count, historyOn: store.value.persistHistory,
                              markWatched: { state.markSelection(in: entries, watched: true) },
                              markUnwatched: { state.markSelection(in: entries, watched: false) },
                              play: { state.playSelection(in: entries) }, cancel: { state.clearSelection() })
                .padding(.bottom, FlayerSpace.lg)
                .transition(FlayerMotion.transition(.move(.bottom), reduceMotion: reduceMotion))
        }
    }

    @ViewBuilder private var notices: some View {
        if let failure = openFailure {
            ErrorCard(error: failure, session: session).frame(maxWidth: host == .page ? RoomMetrics.lineWidth : nil, alignment: .leading)
        }
        if let message = state.driveIssue?.message ?? state.error {
            issueBlock(message)
        }
        if let note = state.driveNote {
            HStack(spacing: FlayerSpace.gap) {
                ProgressView().controlSize(.small)
                Text(note).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
            }
        }
        if state.disconnected {
            FlayerInlineNotice(text: FL("网盘连接已断开，下面是上次列出的内容。"), actions: [FlayerNoticeAction(title: FL("重试")) { state.retry() }], status: .warning)
                .flayerLayoutProbe("drive.notice.disconnected")
        }
        if !isLibrary, state.form == nil {
            if showsBrowserOnlineNotice { onlinePosterNotice }
            if DriveFolderNotices.showsMetered(state.pictureStatus) {
                FlayerInlineNotice(text: FL("当前网络按流量计费，没有从网盘读取视频画面。"),
                                   actions: [FlayerNoticeAction(title: FL("仍然读取")) { state.allowMeteredReads() }])
            }
            if DriveFolderNotices.showsHistoryOff(persistHistory: store.value.persistHistory, acknowledged: state.historyNoticeIsAnswered(host: host)) {
                FlayerInlineNotice(text: FL("记录播放历史与媒体库已关闭：不查找海报，读取的画面不保存，不能标记已看。"),
                                   actions: [FlayerNoticeAction(title: FL("打开设置")) {
                                       state.answerHistoryNotice(host: host)
                                       session.onShowSettings?(.general)
                                   }])
            }
        }
    }

    private var onlinePosterNotice: some View {
        FlayerInlineNotice(text: FlayerOnlinePosterNotice.text, actions: [
            FlayerNoticeAction(title: FL("知道了")) {
                store.keepOnlinePosterMatching()
                session.syncDrivePicturePolicy()
            },
            FlayerNoticeAction(title: FL("关闭联网匹配")) {
                store.turnOffOnlinePosterMatching()
                session.syncDrivePicturePolicy()
            },
        ])
        .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
    }

    /// The failure of a listing or a drive's own state: the message with the provider's fix, 打开应用 and 重试, as before.
    private func issueBlock(_ message: String) -> some View {
        HStack(spacing: FlayerSpace.gap) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(FlayerPalette.warning).accessibilityHidden(true)
            Text(message).flayerFont(.surfaceBody).foregroundStyle(FlayerPalette.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                .flayerLayoutProbe("drive.notice.detail")
            if let action = state.driveIssue?.action {
                FlayerPillButton(title: action.title, style: .secondary, size: .compact) { state.runDriveIssueAction() }
            }
            if state.driveIssue?.openApplicationBundleID != nil {
                FlayerPillButton(title: FL("打开应用"), style: .secondary, size: .compact) { state.openDriveApplication() }
            }
            FlayerPillButton(title: FL("重试"), style: .secondary, size: .compact) { state.retry() }
        }
        .padding(.vertical, FlayerMetrics.noticePaddingVertical).padding(.horizontal, host == .page ? 0 : FlayerMetrics.noticePaddingHorizontal)
        // On the ground a notice has no tray (`FlayerInlineNotice` has none there either).
        .background { if host == .overlay { RoundedRectangle(cornerRadius: FlayerRadius.notice, style: .continuous).fill(FlayerPalette.quietFill) } }
        .frame(maxWidth: host == .page ? RoomMetrics.lineWidth : nil, alignment: .leading)
    }

    @ViewBuilder private func listing(compact: Bool, margin: CGFloat, scroll: FlayerScrollProxy, viewportSize: CGSize) -> some View {
        let sort = store.value.driveBrowserSort, showsSubtitles = store.value.driveBrowserShowsSubtitles
        let entries = state.visibleEntries(sort: sort, showsSubtitles: showsSubtitles)
        let centeredMinHeight = max(viewportSize.height - (host == .page ? FlayerMetrics.homeBottomInset : FlayerSpace.lg) - FlayerSpace.xl, 180)
        if state.loading, state.files.isEmpty {
            if state.phase == .slow {
                FlayerInlineNotice(text: FL("网盘响应较慢，仍在等待…"), actions: [FlayerNoticeAction(title: FL("取消")) { state.goUp() }])
            }
            if state.phase.showsSkeleton { DriveSkeleton(layout: store.value.driveBrowserLayout, compact: compact) }
        } else if entries.isEmpty, state.isArranging(sort: sort, showsSubtitles: showsSubtitles) {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(.top, FlayerSpace.xl)
        } else if state.files.isEmpty || (!showsSubtitles && entries.isEmpty && state.filter.isEmpty) {
            emptyFolder(hiddenSubtitles: showsSubtitles ? 0 : DriveBrowserOrdering.subtitleCount(state.files))
                .frame(maxWidth: .infinity, minHeight: centeredMinHeight, alignment: .center)
        } else if entries.isEmpty {
            FlayerEmptyState(symbol: "line.3.horizontal.decrease", title: FL("没有名称包含“\(verbatim: state.filter)”的项目"),
                             actionTitle: FL("清除筛选")) { state.filter = "" }
                .frame(maxWidth: .infinity, minHeight: centeredMinHeight, alignment: .center)
        } else {
            fileList(entries, compact: compact, margin: margin, viewportWidth: viewportSize.width, scroll: scroll)
                .allowsHitTesting(!state.disconnected)
        }
    }

    private func emptyFolder(hiddenSubtitles: Int) -> some View {
        var message = FL("只显示视频和文件夹。")
        if hiddenSubtitles > 0 { message += "\n" + FL("这里有 \(hiddenSubtitles) 个字幕文件，可以在“更多选项”中显示。") }
        return FlayerEmptyState(symbol: "folder", title: FL("这个文件夹里没有视频"), message: message)
    }

    /// Folders and files are one listing (its order puts the folders first), as tiles of one size or as rows of one list (spec 2.3, 2.4).
    private func fileList(_ entries: [NetworkShareEntry], compact: Bool, margin: CGFloat, viewportWidth: CGFloat, scroll: FlayerScrollProxy) -> some View {
        let layout = store.value.driveBrowserLayout
        return ZStack(alignment: .topLeading) {
            switch layout {
            case .grid: grid(entries, compact: compact, margin: margin, viewportWidth: viewportWidth, scroll: scroll).transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
            case .list: list(entries, compact: compact, margin: margin, viewportWidth: viewportWidth, scroll: scroll).transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
            }
        }
        .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: layout)
        .background { if browserIsActive { selectAllShortcut(entries) } }
    }

    /// The pointer or the keyboard rests on a folder: its picture goes onto the ground. The panel over a film has no ground.
    private func rest(on entry: NetworkShareEntry) {
        guard host == .page else { return }
        dwell.rest(on: entry.id) { [ground, state] in
            let picture = state.folderArtModel(for: entry), revision = state.filesRevision
            groundReading.value?.cancel()
            groundReading.value = Task {
                guard let found = await picture?.ground(), !Task.isCancelled, state.filesRevision == revision else { return }
                switch found {
                case .wide(let image, let query): ground.value = DriveGround(id: entry.id, image: image, query: query)
                case .poster(let image): ground.value = DriveGround(id: entry.id, poster: image)
                }
            }
        }
    }

    private func itemBuilt(_ id: URL) {
        state.entryAppeared(id)
        if pendingFocus.value == id { focusedItem = id; pendingFocus.value = nil }
    }

    private func itemGone(_ id: URL) {
        state.entryDisappeared(id)
        places.rects[id] = nil
    }

    private func grid(_ entries: [NetworkShareEntry], compact: Bool, margin: CGFloat, viewportWidth: CGFloat, scroll: FlayerScrollProxy) -> some View {
        let minimum = DriveGridMetrics.minimumTileWidth * textScale
        let fallbackWidth = DriveGridMetrics.effectiveGridWidth(measuredGridWidth: 0, viewportWidth: viewportWidth, margin: margin)
        let effectiveWidth = DriveGridMetrics.effectiveGridWidth(measuredGridWidth: gridWidth.width, viewportWidth: viewportWidth, margin: margin)
        let columns = DriveGridMetrics.columnCount(contentWidth: effectiveWidth, textScale: textScale)
        let titleWidth = DriveGridMetrics.tileTitleWidth(gridWidth: effectiveWidth, textScale: textScale)
        let rowReserves = state.rowReservesSecondTitleLine(for: entries, columns: columns, tileTitleWidth: titleWidth, textScale: textScale)
        return LazyVGrid(columns: [GridItem(.adaptive(minimum: minimum), spacing: DriveGridMetrics.spacing, alignment: .top)], alignment: .leading,
                         spacing: DriveGridMetrics.rowSpacing) {
            ForEach(entries) { entry in
                let item = state.itemData(for: entry)
                let order = state.order(of: entry), rowIndex = order / columns
                DriveGridTile(item: item, picture: state.pictureModel(for: entry, order: order),
                              folderPicture: state.folderArtModel(for: entry), context: context(for: item, in: entries, compact: compact),
                              reserveTitleLines: rowIndex < rowReserves.count ? rowReserves[rowIndex] : false,
                              onAppearEntry: { itemBuilt(entry.id) }, onDisappearEntry: { itemGone(entry.id) })
                    .contextMenu { itemMenu(item, in: entries) }
                    .focused($focusedItem, equals: entry.id)
                    .modifier(DriveItemPlace(id: entry.id, places: places, isOn: host == .page))
            }
        }
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }, action: { gridWidth.update($0, fallback: fallbackWidth) })
        .onChange(of: DriveGridMetrics.pictureWidth(gridWidth: effectiveWidth, textScale: textScale), initial: true) { _, width in state.showTiles(pictureWidth: width) }
        .padding(.horizontal, -FlayerSpace.xs)
        .onDisappear { gridWidth.clearWithoutPublishing() }
        .focusSection()
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
            moveFocus(press, in: entries, columns: columnsNow(viewportWidth: viewportWidth, margin: margin), scroll: scroll)
        }
        .onKeyPress(keys: KeyEquivalent.backspaces, phases: .down, action: goUpWithTheKeyAboveReturn)
    }

    /// One band of light: on the row the keyboard is at, otherwise on the folder whose picture is on the ground. What is selected says so itself.
    private func list(_ entries: [NetworkShareEntry], compact: Bool, margin: CGFloat, viewportWidth: CGFloat, scroll: FlayerScrollProxy) -> some View {
        RoomBeamList(selection: focusedItem ?? (host == .page ? ground.value?.folder : nil), isLazy: true, speaksSelection: false) {
            ForEach(entries) { entry in
                let item = state.itemData(for: entry)
                DriveListRow(item: item, picture: state.pictureModel(for: entry, order: state.order(of: entry)),
                             folderPicture: state.folderArtModel(for: entry), context: context(for: item, in: entries, compact: compact),
                             onAppearEntry: { itemBuilt(entry.id) }, onDisappearEntry: { itemGone(entry.id) })
                    .contextMenu { itemMenu(item, in: entries) }
                    .focused($focusedItem, equals: entry.id)
                    // No `perform`: the row has its keys already, and the arrows are the listing's.
                    .roomBeamRow(entry.id)
                    .transformEnvironment(\.flayerHoverOverride) { if state.snapshotHovered == entry.id { $0 = true } }
                    .modifier(DriveItemPlace(id: entry.id, places: places, isOn: host == .page))
            }
        }
        .frame(maxWidth: RoomMetrics.fileListWidth, alignment: .leading)
        // The pictures stand at the text's edge; the light under a row begins before it.
        .padding(.leading, -RoomMetrics.beamLead)
        .focusSection()
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
            moveFocus(press, in: entries, columns: columnsNow(viewportWidth: viewportWidth, margin: margin), scroll: scroll)
        }
        .onKeyPress(keys: KeyEquivalent.backspaces, phases: .down, action: goUpWithTheKeyAboveReturn)
    }

    private func goUpWithTheKeyAboveReturn(_ press: KeyPress) -> KeyPress.Result {
        guard press.modifiers.isEmpty else { return .ignored }
        return perform(.backspace) ? .handled : .ignored
    }

    /// The columns of the layout that is chosen. While one fades into the other the one that goes may still hear the key.
    private func columnsNow(viewportWidth: CGFloat, margin: CGFloat) -> Int {
        guard store.value.driveBrowserLayout == .grid else { return 1 }
        let width = DriveGridMetrics.effectiveGridWidth(measuredGridWidth: gridWidth.width, viewportWidth: viewportWidth, margin: margin)
        return DriveGridMetrics.columnCount(contentWidth: width, textScale: textScale)
    }

    /// An arrow key in the grid or the list: ⌘↓ opens the focused item, the arrows move the focus (and scroll it into view).
    private func moveFocus(_ press: KeyPress, in entries: [NetworkShareEntry], columns: Int, scroll: FlayerScrollProxy) -> KeyPress.Result {
        guard !entries.isEmpty else { return .ignored }
        guard let current = pendingFocus.value ?? focusedItem, let index = entries.firstIndex(where: { $0.id == current }) else {
            guard press.modifiers.isEmpty, let start = DriveKeyboard.startIndex(rememberedID: state.focusedID, in: entries.map(\.id)) else { return .ignored }
            stand(on: entries[start].id, scroll: scroll)
            return .handled
        }
        if press.modifiers.contains(.command) {
            guard press.key == .downArrow else { return .ignored }
            return perform(.commandDown, on: state.itemData(for: entries[index]), in: entries) ? .handled : .ignored
        }
        guard !press.modifiers.contains(.option), !press.modifiers.contains(.control) else { return .ignored }
        let arrow: DriveKeyboard.Arrow
        switch press.key {
        case .leftArrow: arrow = .left
        case .rightArrow: arrow = .right
        case .upArrow: arrow = .up
        default: arrow = .down
        }
        guard let next = DriveKeyboard.move(from: index, count: entries.count, columns: columns, arrow: arrow) else { return .handled }
        stand(on: entries[next].id, scroll: scroll)
        return .handled
    }

    /// An arrow leads to this item. Where the layout has just changed it is now the one that keeps the keyboard (`keepPlace`).
    private func stand(on id: URL, scroll: FlayerScrollProxy) {
        if places.kept != nil { places.kept = id }
        pendingFocus.value = id
        reveal(id, scroll: scroll)
        focusedItem = id
    }

    /// ⌘A selects every video shown, while the filter field is empty (in a field with text it selects the text).
    @ViewBuilder private func selectAllShortcut(_ entries: [NetworkShareEntry]) -> some View {
        if state.filter.isEmpty {
            Button("") { state.selectAll(in: entries) }
                .keyboardShortcut("a", modifiers: .command)
                .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
        }
    }

    /// Only a subtitle file asks whether a film is there: the others would all be evaluated again when the camera arrives.
    func context(for item: DriveItemData, in entries: [NetworkShareEntry], compact: Bool) -> DriveItemContext {
        DriveItemContext(
            seed: DriveGeneratedLabel.seed(seriesTitle: state.folderSeriesTitle, folderName: state.path.last?.title ?? ""),
            isSelected: state.itemSelection.contains(item.id), isFocused: focusedItem == item.id || state.snapshotFocused == item.id, historyOn: store.value.persistHistory, mediaIsOpen: item.kind == .subtitle && session.filmIsHere, narrow: compact, disconnected: state.disconnected,
            hoveredOverride: state.snapshotHovered == item.id ? true : nil,
            click: { command, shift, count, fromMouse in
                state.click(item.entry, command: command, shift: shift, clickCount: count, in: entries, mediaIsOpen: session.filmIsHere, fromMouse: fromMouse)
            },
            play: { state.playQueue(item.entry, queue: entries, fromStart: false) },
            showDetail: state.openDetail == nil ? nil : { state.openDetail?(item.entry) },
            toggleWatched: { state.mark([item.entry], watched: item.phase != .watched) },
            keyPress: { chord in perform(chord, on: item, in: entries) },
            onSpace: { if host == .overlay, session.filmIsHere { session.togglePlay() } },
            rest: { rest(on: item.entry) }, leave: { [dwell] in dwell.leave(item.id) }, sight: sight)
    }

    /// The context menu of an item (spec 2.5): a video, a selection, a folder, a subtitle file (the entries are `DriveMenus.context`).
    @ViewBuilder private func itemMenu(_ item: DriveItemData, in entries: [NetworkShareEntry]) -> some View {
        let menu = DriveMenus.context(kind: item.kind, isInSelection: state.itemSelection.contains(item.id), selectionCount: state.itemSelection.count,
                                      isResumable: item.isResumable, hasDetail: state.openDetail != nil, isWatched: item.phase == .watched,
                                      historyOn: store.value.persistHistory, cinema: cinemaMenuState(for: item))
        DriveMenuList(entries: menu) { runContext($0, item: item, in: entries) }
    }

    /// Reads what the cinema item needs when the page appears (spec 6.3): the catalogue (only when nothing has been read yet) and the list
    /// of drives that can become sources. Reads the database only: nothing is scanned and the service is not started. With the cinema off,
    /// or in a picture or a UI test, the cinema is not touched.
    private func prepareCinema() {
        guard !isolated, !FlayerSnapshotMode.isActive, store.value.allowsLocal(.cinema) else { return }
        let cinema = session.cinema
        if cinema.snapshot.allTitles.isEmpty && cinema.sources.isEmpty { _ = cinema.refresh() }
        cinema.refreshConnectableDrives()
    }

    /// The cinema item of an item's menu (spec 6.2, 6.6): only for a folder or one video that is not part of a selection, only with the
    /// cinema switched on, and only when the item maps to a source. The cinema is not touched (nor built) while its switch is off.
    private func cinemaMenuState(for item: DriveItemData) -> DriveCinemaMenuState? {
        guard !state.itemSelection.contains(item.id) else { return nil }
        let target = DriveCinemaRules.target(for: item.entry, kind: item.kind, driveID: state.currentFolderRef?.source.driveID)
        return DriveCinemaRules.menuState(preferences: store.value, target: target, actions: { .live(session: session, state: state) })
    }

    private func runContext(_ action: DriveMenuAction, item: DriveItemData, in entries: [NetworkShareEntry]) {
        let session = session, state = state
        let hooks = DriveContextHooks(
            showStale: { session.ui.showOSD(DriveStaleActionRules.notice, symbol: "exclamationmark.triangle") },
            copy: { Self.copy($0) },
            addToCinema: { target in
                // The switch may have gone off while the menu was open: nothing builds the cinema then.
                guard (session.attachedPreferences ?? .shared).value.allowsLocal(.cinema) else { return }
                Task { await DriveCinemaActions.live(session: session, state: state).add(target) }
            },
            removeFromCinema: { target, name in DriveCinemaActions.confirmAndRemove(target, name: name, session: session, state: state) })
        state.runContextAction(action, entry: item.entry, in: entries, mediaIsOpen: session.filmIsHere, hooks: hooks)
    }

    private static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // MARK: Jellyfin / Emby: today's poster grid inside the page

    @ViewBuilder private func libraryGrid(innerWidth: CGFloat, frame: RoomLayout.Frame? = nil) -> some View {
        if state.driveIssue == nil, state.error == nil {
            NASLibraryGrid(state: state, innerWidth: innerWidth, frame: frame, rest: host == .page ? restOnItem : nil, leave: { [dwell] in dwell.leave($0.id) })
        }
    }

    private func restOnItem(_ item: MediaServerItem, poster: @escaping () -> NSImage?) {
        guard case .server(let account)? = state.selection else { return }
        dwell.rest(on: item.id) { [ground] in
            if let picture = poster() { ground.value = DriveGround(account: account, item: item, poster: picture) }
        }
    }

    // MARK: Footnote (2.7)

    /// The provider's note and the figures of the pictures being read: in the page's header, or pinned under the panel's list.
    private func footnote<Line: View>(@ViewBuilder _ line: @escaping (String) -> Line) -> some View {
        DriveFootnoteLine(provider: state.visibleFootnote, showsDone: state.showsReadingDone, driveID: state.currentFolderRef?.source.driveID,
                          reading: state.pictureReading, line: line)
    }

    private func pinnedFootnote(margin: CGFloat) -> some View {
        footnote { text in
            VStack(alignment: .leading, spacing: 0) {
                Divider().overlay(FlayerPalette.hairline)
                Text(text).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, margin)
                    .padding(.vertical, FlayerSpace.sm)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

/// Follows the figures of the pictures being read by itself: they change with every picture, the page does not.
private struct DriveFootnoteLine<Line: View>: View {
    let provider: String?
    let showsDone: Bool
    let driveID: String?
    @ObservedObject var reading: DrivePictureReading
    @ViewBuilder let line: (String) -> Line

    var body: some View {
        if let text = DriveFootnote.text(provider: provider, status: reading.status, showsDone: showsDone, driveID: driveID) { line(text) }
    }
}

// MARK: - Menu entries

/// Draws `DriveMenus` entries as the items of a real menu: actions, checkmark items, submenus and dividers.
struct DriveMenuList: View {
    let entries: [DriveMenuEntry]
    let run: (DriveMenuAction) -> Void

    var body: some View {
        ForEach(entries) { entry in
            switch entry.role {
            case .divider:
                Divider()
            case .action:
                Button(entry.title) { if let action = entry.action { run(action) } }.disabled(!entry.isEnabled).help(entry.help)
            case .checked(let on):
                Toggle(entry.title, isOn: Binding(get: { on }, set: { _ in if let action = entry.action { run(action) } }))
            case .submenu(let children):
                Menu(entry.title) { DriveMenuList(entries: children, run: run) }
            }
        }
    }
}

/// The grid's real measured outer width (`LazyVGrid` width, accounting for legacy always-visible scroll bars).
/// Publishes only when the integer width bucket diverges from the active width (or initial viewport fallback),
/// so overlay-scroller initial layout triggers zero redundant redraws (t25-fix2:S2).
final class DriveGridWidth: ObservableObject {
    private(set) var width: CGFloat = 0

    func update(_ newWidth: CGFloat, fallback: CGFloat) {
        guard newWidth > 0 else { return }
        let newBucket = Int(newWidth.rounded(.down))
        if width <= 0 {
            let fallbackBucket = Int(fallback.rounded(.down))
            if newBucket != fallbackBucket {
                objectWillChange.send()
            }
            width = newWidth
            return
        }
        if Int(width.rounded(.down)) != newBucket {
            objectWillChange.send()
            width = newWidth
        }
    }

    func clearWithoutPublishing() {
        width = 0
    }
}

// MARK: - Keys

extension KeyEquivalent {
    /// The key above Return. It sends U+007F, which `.delete` (U+0008) does not match.
    static let backspaces: Set<KeyEquivalent> = [.delete, KeyEquivalent("\u{7F}")]
}

/// Who is given the keyboard when a level of the sources comes in.
private enum DriveTaker: Equatable {
    /// A tile of the wall of sources.
    case source(String)
    case firstItem

    var source: String? { if case .source(let id) = self { return id } else { return nil } }
}

// MARK: - Where things are, and what is on the ground

/// The folder, or the item of a media server, that is on the ground. It holds the picture itself: a line that has scrolled away lets go of
/// its own.
struct DriveGround: Equatable {
    /// The folder whose line is lit; nil for an item of a media server.
    let folder: URL?
    let subject: RoomSubject

    /// `query`: the title the folder's name says, under which its still is asked for.
    init(id: URL, image: NSImage, query: DriveLookupQuery? = nil) {
        folder = id
        subject = RoomSubject(id: "drive|" + id.absoluteString, source: query.map { .drive($0, still: image, poster: nil) } ?? .pictures(still: image, poster: nil))
    }

    /// Only a poster is known: the window lays it out as it does for any film without a wide picture.
    init(id: URL, poster: NSImage) {
        folder = id
        subject = RoomSubject(id: "drive|" + id.absoluteString, source: .pictures(still: nil, poster: poster))
    }

    init(account: UUID, item: MediaServerItem, poster: NSImage) {
        folder = nil
        subject = RoomSubject(id: "server|\(account.uuidString)|\(item.id)", source: .server(account, item, poster: poster))
    }
}

/// Where the items on screen stand, for the arrows. Nothing is drawn from it.
final class DriveItemPlaces: ObservableObject {
    var rects: [URL: CGRect] = [:]
    var viewport: CGFloat = 0
    /// The item that keeps the keyboard while the layout changes, and the task that sees to it.
    var kept: URL?
    var keeping: Task<Void, Never>?
}

private struct DriveItemPlace: ViewModifier {
    let id: URL
    let places: DriveItemPlaces
    let isOn: Bool

    @ViewBuilder func body(content: Content) -> some View {
        if isOn {
            content.onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(HomeWallGeometry.space)) }, action: { places.rects[id] = $0 })
        } else {
            content
        }
    }
}

/// The first row of a page's head.
enum DriveHeadGeometry {
    /// Beside the open filter of a narrow window the way back is shorter than elsewhere (`HomeBackBarGeometry.stickyShare`): the field and the
    /// switch need the room.
    static let backShareBesideField: CGFloat = 0.25
}

// MARK: - Skeleton

/// Eight blocks in the geometry of the layout that will replace them (spec 2.6): a 16:9 picture or the small one of a row, and two bars of
/// 60 % and 40 % of the text width. Static: nothing moves.
struct DriveSkeleton: View {
    let layout: DriveBrowserLayout
    var compact = false
    @Environment(\.flayerTextScale) private var textScale
    @Environment(\.flayerFamily) private var family

    /// The title of a `FlayerPosterTile`.
    private var gridTitle: FlayerFontSpec { family == .room ? FlayerFontSpec(size: FlayerTextStyle.roomCaption.baseSize, weight: .semibold) : FlayerTextStyle.cardTitle.spec }

    var body: some View {
        switch layout {
        case .grid:
            let minimum = DriveGridMetrics.minimumTileWidth * textScale
            LazyVGrid(columns: [GridItem(.adaptive(minimum: minimum), spacing: DriveGridMetrics.spacing, alignment: .top)],
                      alignment: .leading, spacing: DriveGridMetrics.rowSpacing) {
                ForEach(0..<8, id: \.self) { index in
                    VStack(alignment: .leading, spacing: FlayerMetrics.posterTextGap) {
                        RoundedRectangle(cornerRadius: RoomMetrics.posterRadius, style: .continuous).fill(FlayerPalette.quietFill).aspectRatio(16 / 9, contentMode: .fit)
                            .flayerLayoutProbe("drive.skeleton.\(index).picture")
                        VStack(alignment: .leading, spacing: FlayerMetrics.posterCaptionGap) {
                            SkeletonBar(fraction: 0.6, font: gridTitle, alignment: .center, probe: "drive.skeleton.\(index).long")
                            SkeletonBar(fraction: 0.4, font: FlayerTextStyle.cardCaption.spec, alignment: .center, probe: "drive.skeleton.\(index).short")
                        }
                    }
                    .padding(FlayerSpace.xs)
                }
            }
            .padding(.horizontal, -FlayerSpace.xs)
            .accessibilityHidden(true)
        case .list:
            let thumbnail = DriveGridMetrics.thumbnailSize(narrow: compact)
            VStack(spacing: 0) {
                ForEach(0..<8, id: \.self) { index in
                    HStack(spacing: FlayerSpace.md) {
                        RoundedRectangle(cornerRadius: RoomMetrics.posterRadius, style: .continuous).fill(FlayerPalette.quietFill)
                            .frame(width: thumbnail.width, height: thumbnail.height)
                            .flayerLayoutProbe("drive.skeleton.\(index).picture")
                        VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                            SkeletonBar(fraction: 0.6, font: FlayerTextStyle.rowLabel.spec(emphasized: true), probe: "drive.skeleton.\(index).long")
                            SkeletonBar(fraction: 0.4, font: FlayerTextStyle.cardCaption.spec, probe: "drive.skeleton.\(index).short")
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.vertical, FlayerSpace.gap)
                }
            }
            .frame(maxWidth: RoomMetrics.fileListWidth, alignment: .leading)
            .accessibilityHidden(true)
        }
    }
}

/// A bar in the middle of a line of text: as high as the line that will stand there, so that nothing moves when it comes.
private struct SkeletonBar: View {
    let fraction: CGFloat
    let font: FlayerFontSpec
    var alignment: Alignment = .leading
    let probe: String

    var body: some View {
        Text(FL("文件夹")).flayerFont(font).lineLimit(1).hidden()
            .frame(maxWidth: .infinity)
            .overlay {
                GeometryReader { proxy in
                    RoundedRectangle(cornerRadius: FlayerRadius.xxs, style: .continuous).fill(FlayerPalette.quietFill)
                        .frame(width: proxy.size.width * fraction, height: 10)
                        .flayerLayoutProbe(probe)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
                }
            }
    }
}
