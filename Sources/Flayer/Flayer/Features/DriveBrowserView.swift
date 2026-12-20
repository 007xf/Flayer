import AppKit
import SwiftUI

/// The network-drive browser (NAS 与媒体库): one view, two hosts. As a page of the home column (nothing plays) it sits under the
/// home top row; over a playing video it is the panel of today's overlay. Both show the same levels: the sources (root), a source or
/// folder, and the add forms. The folder content of this stage is a plain list; the grid, the list rows and the detail page follow.
/// (drive-browser spec 1, 2.1, 2.2, 2.6, 2.7)
struct DriveBrowserView: View {
    let session: FlayerSession
    let host: DriveBrowserHost
    /// The home column around the page host (nil in tests and for the panel host).
    var home: DriveHomeChrome?
    @ObservedObject private var state: NASBrowserState
    @Bindable private var store = FlayerPreferencesStore.shared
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

    init(session: FlayerSession, host: DriveBrowserHost, home: DriveHomeChrome? = nil, state: NASBrowserState? = nil) {
        self.session = session
        self.host = host
        self.home = home
        _state = ObservedObject(wrappedValue: state ?? session.driveBrowser)
    }

    @StateObject private var cloudSheet = FlayerLocal<CloudService?>(nil)

    private var isolated: Bool { FlayerUITestEnvironment.requested && !FlayerSnapshotMode.isActive }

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
        .onChange(of: state.filesRevision) { _, _ in pendingFocus.value = nil }
        .onChange(of: state.arrangedRevision) { _, _ in pendingFocus.value = nil }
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
        .onDisappear { state.endBrowserSession() }
    }

    // MARK: Hosts

    private var pageHost: some View {
        GeometryReader { proxy in
            let compact = proxy.size.width < FlayerMetrics.homeContentBreakpoint
            let showingDetail = state.detail != nil && !isolated
            ZStack(alignment: .top) {
                ZStack(alignment: .top) {
                    chrome(compact: compact, margin: compact ? FlayerSpace.lg : FlayerMetrics.homeMargin)
                        .padding(.top, FlayerMetrics.homeTopRowHeight)
                    homeTopRow
                }
                .opacity(showingDetail ? 0 : 1)
                .allowsHitTesting(!showingDetail)
                .disabled(showingDetail)
                .accessibilityHidden(showingDetail)

                if let level = state.detail, !isolated {
                    // The detail level draws its own top row (the back pill, the sticky play button).
                    DriveDetailScreen(session: session, state: state, level: level, host: .page, home: home, size: proxy.size)
                        .id(ObjectIdentifier(level.binding))
                        .transition(FlayerMotion.transition(.move(.trailing), reduceMotion: reduceMotion))
                }
            }
            .animation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion), value: state.detail?.entry.id)
        }
    }

    /// The home column's top row (search field, compact form), drawn here because the detail level replaces it.
    @ViewBuilder private var homeTopRow: some View {
        if let home {
            HomeTopRow(compact: home.layout.compactTopRow, scrolled: false, page: home.page, selectPage: home.selectPage,
                       openSearch: { session.ui.overlay = .mediaSearch }, openPalette: { session.ui.overlay = .palette }, openAction: { $0.run(session: session) })
        }
    }

    private var overlayHost: some View {
        GeometryReader { proxy in
            let size = DriveBrowserOverlaySize.size(in: proxy.size, inset: FlayerSpace.xl)
            let showingDetail = state.detail != nil && !isolated
            ZStack {
                chrome(compact: size.width < FlayerMetrics.homeContentBreakpoint, margin: FlayerSpace.lg)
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

    @ViewBuilder private func chrome(compact: Bool, margin: CGFloat) -> some View {
        if isolated {
            FlayerEmptyState(symbol: "server.rack", title: FL("GUI 隔离验收不连接网络共享或媒体服务器"),
                             message: FL("此环境不访问局域网、钥匙串或已挂载的网络卷。"))
                .frame(maxHeight: .infinity)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                header(compact: compact, margin: margin)
                if host == .overlay { Divider().overlay(FlayerPalette.hairline) }
                levelContent(compact: compact, margin: margin)
            }
        }
    }

    // MARK: Header (2.1, 2.2)

    private func header(compact: Bool, margin: CGFloat) -> some View {
        HStack(alignment: .top, spacing: FlayerSpace.md) {
            if !state.isRoot {
                FlayerIconButton(symbol: "chevron.left", label: FL("返回 \(verbatim: state.parentTitle)"), size: FlayerMetrics.rowButton) { state.goUp() }
                    .padding(.top, FlayerSpace.xxs)
            }
            if compact, state.isFilterFieldOpen, showsFilter {
                filterField(width: nil, compact: true)
                FlayerIconButton(symbol: "xmark", label: FL("清除筛选"), size: FlayerMetrics.rowButton) { state.filter = ""; state.isFilterFieldOpen = false }
            } else {
                titleBlock(compact: compact)
                Spacer(minLength: 0)
                trailing(compact: compact)
            }
        }
        .padding(.horizontal, margin)
        .padding(.top, host == .overlay ? FlayerSpace.md : FlayerSpace.xs)
        .padding(.bottom, FlayerSpace.md)
        .onChange(of: compact) { _, isCompact in
            if !isCompact, state.isFilterFieldOpen { state.isFilterFieldOpen = false }
        }
    }

    /// The filter, the layout switch and the options menu belong to a listing, not to the root, a form or a media server's poster grid.
    private var showsFilter: Bool {
        !state.isRoot && state.form == nil && !isLibrary && state.driveIssue == nil && state.error == nil
    }

    private var isLibrary: Bool {
        if case .library = state.path.last?.target { return true }
        return false
    }

    private func titleBlock(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
            Text(FlayerDisplayText.displayName(headerTitle)).flayerFont(.sectionTitle).foregroundStyle(FlayerPalette.textPrimary)
                .lineLimit(1).truncationMode(.middle)
                .accessibilityAddTraits(.isHeader)
                .help(state.isRoot ? "" : FlayerDisplayText.displayName(state.levelTitle))
            if state.isRoot {
                Text(FL("选择一个来源")).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
            } else {
                breadcrumb(compact: compact)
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

    private func breadcrumb(compact: Bool) -> some View {
        let form = state.form.map { NASBrowserState.formTitle($0, draft: state.webDAVDraft) }
        let items = DriveCrumbs.items(rootTitle: FL("NAS 与媒体库"), path: state.levelTitles, formTitle: form, compact: compact)
        return FlayerScrollView(.horizontal) {
            HStack(spacing: FlayerSpace.xs) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    if index > 0 {
                        Image(systemName: "chevron.right").font(.flayerGlyph(FlayerMetrics.minimumTextSize, weight: .semibold))
                            .foregroundStyle(FlayerPalette.textTertiary).accessibilityHidden(true)
                    }
                    crumb(item)
                }
            }
        }
        .frame(height: FlayerMetrics.minimumTextSize + FlayerSpace.md)
    }

    @ViewBuilder private func crumb(_ item: DriveCrumbs.Item) -> some View {
        let color = item.isCurrent ? FlayerPalette.textPrimary : FlayerPalette.textSecondary
        if let title = item.title, let level = item.level {
            Button { go(to: level) } label: { Text(title).flayerFont(.cardCaption).foregroundStyle(color).lineLimit(1) }
                .buttonStyle(FlayerPlainButtonStyle()).focusEffectDisabled()
        } else {
            Text(item.title ?? "…").flayerFont(.cardCaption).foregroundStyle(color).lineLimit(1)
        }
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
                optionsMenu
                if showsFilter { layoutSwitch }
            }
            if host == .overlay {
                FlayerIconButton(symbol: "xmark", label: FL("关闭", context: "close"), size: FlayerMetrics.rowButton) { session.ui.overlay = .none }
            }
        }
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

    private var layoutSwitch: some View {
        FlayerSegmented(selection: $store.value.driveBrowserLayout,
                        items: [FlayerSegmentItem(value: DriveBrowserLayout.grid, title: FL("网格"), symbol: "square.grid.2x2"),
                                FlayerSegmentItem(value: DriveBrowserLayout.list, title: FL("列表"), symbol: "list.bullet")],
                        compact: true)
            .fixedSize(horizontal: true, vertical: false)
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
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden)
        .padding(.horizontal, FlayerMetrics.chipPadding)
        .frame(minHeight: FlayerMetrics.chipHeight)
        .background(Capsule().fill(FlayerPalette.selectedFill))
        .contentShape(Capsule())
        .fixedSize()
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
        } label: {
            Image(systemName: "ellipsis.circle").font(.flayerGlyph(FlayerMetrics.rowButton * 0.46, weight: .semibold))
                .foregroundStyle(FlayerPalette.textPrimary)
                .frame(width: FlayerMetrics.rowButton, height: FlayerMetrics.rowButton)
                .contentShape(Circle())
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden)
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
        if let form = state.form {
            FlayerCenteredColumn(maxWidth: formColumnWidth + margin * 2, padding: 0, alignment: .topLeading) {
                Group {
                    switch form {
                    case .server: NASAddServerForm(state: state, store: store, showsTitle: false)
                    case .share: NASAddShareForm(state: state, store: store, showsTitle: false)
                    case .webdav: NASAddWebDAVForm(state: state, store: store, draft: state.webDAVDraft, showsTitle: false).id(state.webDAVDraft)
                    }
                }
                .padding(.horizontal, margin)
                .padding(.top, FlayerSpace.md)
                .padding(.bottom, host == .page ? FlayerMetrics.homeBottomInset : FlayerSpace.lg)
            }
        } else if state.isRoot {
            rootContent(margin: margin)
        } else {
            folderContent(compact: compact, margin: margin)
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

    @ViewBuilder private func rootContent(margin: CGFloat) -> some View {
        let groups = groups
        if groups.isEmpty {
            GeometryReader { viewport in
                FlayerScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if showsBrowserOnlineNotice {
                            onlinePosterNotice
                                .padding(.horizontal, margin)
                                .padding(.top, host == .overlay ? FlayerSpace.md : FlayerSpace.xs)
                        }
                        Spacer(minLength: 0)
                        NASRootEmpty(addServer: { state.form = .server }, addShare: { state.form = .share })
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, minHeight: viewport.size.height)
                }
            }
        } else {
            FlayerScrollView {
                VStack(alignment: .leading, spacing: FlayerSpace.lg) {
                    if showsBrowserOnlineNotice { onlinePosterNotice }
                    ForEach(groups) { group in
                        VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                            HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.sm) {
                                Text(groupTitle(group.kind)).flayerFont(.cardTitle).foregroundStyle(FlayerPalette.textSecondary)
                                Text(String(group.items.count)).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textTertiary)
                                Spacer(minLength: 0)
                            }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("\(groupTitle(group.kind)), \(group.items.count)")
                            .accessibilityAddTraits(.isHeader)
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 240), spacing: FlayerSpace.md)], alignment: .leading, spacing: FlayerSpace.md) {
                                ForEach(group.items) { item in sourceCard(item) }
                            }
                        }
                    }
                }
                .padding(.horizontal, margin)
                .padding(.top, host == .overlay ? FlayerSpace.md : FlayerSpace.xs)
                .padding(.bottom, host == .page ? FlayerMetrics.homeBottomInset : FlayerSpace.lg)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
    }

    private func groupTitle(_ kind: DriveSourceGroup.Kind) -> String {
        switch kind {
        case .drives: return FL("网盘")
        case .shares: return FL("SMB 共享")
        case .volumes: return FL("已挂载网络卷")
        case .servers: return "Jellyfin · Emby"
        }
    }

    private func sourceCard(_ item: DriveSourceItem) -> some View {
        DriveSourceCard(item: item, open: { open(item) }, manage: manageAction(for: item), disconnect: disconnectAction(for: item))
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
        let sort = store.value.driveBrowserSort, showsSubtitles = store.value.driveBrowserShowsSubtitles
        return VStack(spacing: 0) {
            GeometryReader { viewport in
                ScrollViewReader { proxy in
                    FlayerScrollView {
                        VStack(alignment: .leading, spacing: FlayerSpace.md) {
                            notices
                            if isLibrary {
                                libraryGrid
                            } else if state.driveIssue == nil, state.error == nil {
                                listing(compact: compact, margin: margin, scroll: proxy, viewportSize: viewport.size)
                            }
                        }
                        .padding(.horizontal, margin)
                        .padding(.top, host == .overlay ? FlayerSpace.md : FlayerSpace.xs)
                        .padding(.bottom, listingBottomPadding)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                    .task(id: state.snapshotScrollTarget) {
                        // Offscreen pictures only: a folder of thousands is photographed in the middle.
                        guard FlayerSnapshotMode.isActive, let target = state.snapshotScrollTarget else { return }
                        try? await Task.sleep(for: .milliseconds(400))
                        proxy.scrollTo(target, anchor: .top)
                    }
                    .onChange(of: state.focusStartRequest) { _, _ in
                        guard state.detail == nil, !state.isRoot, state.form == nil else { return }
                        let entries = state.visibleEntries(sort: sort, showsSubtitles: showsSubtitles)
                        guard let idx = DriveKeyboard.startIndex(rememberedID: state.focusedID, in: entries.map(\.id)) else { return }
                        let id = entries[idx].id
                        pendingFocus.value = id
                        withAnimation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion)) { proxy.scrollTo(id) }
                        focusedItem = id
                    }
                    .onChange(of: state.detail?.entry.id) { old, new in
                        guard old != nil, new == nil, session.ui.keyboardFocus.isKeyboardNavigating else { return }
                        let entries = state.visibleEntries(sort: sort, showsSubtitles: showsSubtitles)
                        guard let idx = DriveKeyboard.startIndex(rememberedID: state.focusedID, in: entries.map(\.id)) else { return }
                        let id = entries[idx].id
                        pendingFocus.value = id
                        focusedItem = id
                    }
                }
            }
            .overlay(alignment: .bottom) { selectionBar }
            pinnedFootnote(margin: margin)
        }
        .background { if browserIsActive { levelKeys(compact: compact) } }
        .animation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion), value: state.itemSelection.isEmpty)
        .animation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion), value: openFailure != nil)
        // A large folder is sorted and filtered on a background task whenever its inputs change (spec 8).
        .task(id: state.arrangementInput(sort: sort, showsSubtitles: showsSubtitles)) { await state.arrange(sort: sort, showsSubtitles: showsSubtitles) }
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
            state.click(item.entry, command: false, shift: false, clickCount: effect == .playFocused ? 2 : 1, in: entries, mediaIsOpen: session.hasMedia)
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
            ErrorCard(error: failure, session: session)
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
            FlayerInlineNotice(text: FL("网盘连接已断开，下面是上次列出的内容。"), actions: [FlayerNoticeAction(title: FL("重试")) { state.retry() }])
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
            Text(message).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
            if let action = state.driveIssue?.action {
                FlayerPillButton(title: action.title, style: .secondary, size: .compact) { state.runDriveIssueAction() }
            }
            if state.driveIssue?.openApplicationBundleID != nil {
                FlayerPillButton(title: FL("打开应用"), style: .secondary, size: .compact) { state.openDriveApplication() }
            }
            FlayerPillButton(title: FL("重试"), style: .secondary, size: .compact) { state.retry() }
        }
        .padding(.vertical, FlayerMetrics.noticePaddingVertical).padding(.horizontal, FlayerMetrics.noticePaddingHorizontal)
        .background(RoundedRectangle(cornerRadius: FlayerRadius.notice, style: .continuous).fill(FlayerPalette.quietFill))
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
                .opacity(state.disconnected ? 0.5 : 1)
                .allowsHitTesting(!state.disconnected)
        }
    }

    private func emptyFolder(hiddenSubtitles: Int) -> some View {
        var message = FL("只显示视频和文件夹。")
        if hiddenSubtitles > 0 { message += "\n" + FL("这里有 \(hiddenSubtitles) 个字幕文件，可以在“更多选项”中显示。") }
        return FlayerEmptyState(symbol: "folder", title: FL("这个文件夹里没有视频"), message: message)
    }

    /// The folder's entries as the grid of 16:9 tiles or the list of rows (spec 2.3, 2.4).
    @ViewBuilder private func fileList(_ entries: [NetworkShareEntry], compact: Bool, margin: CGFloat, viewportWidth: CGFloat, scroll: FlayerScrollProxy) -> some View {
        switch store.value.driveBrowserLayout {
        case .grid: grid(entries, compact: compact, margin: margin, viewportWidth: viewportWidth, scroll: scroll)
        case .list: list(entries, compact: compact, scroll: scroll)
        }
    }

    private func grid(_ entries: [NetworkShareEntry], compact: Bool, margin: CGFloat, viewportWidth: CGFloat, scroll: FlayerScrollProxy) -> some View {
        let minimum = DriveGridMetrics.minimumTileWidth * textScale, maximum = max(DriveGridMetrics.maximumTileWidth, minimum * 1.45)
        let fallbackWidth = DriveGridMetrics.effectiveGridWidth(measuredGridWidth: 0, viewportWidth: viewportWidth, margin: margin)
        let effectiveWidth = DriveGridMetrics.effectiveGridWidth(measuredGridWidth: gridWidth.width, viewportWidth: viewportWidth, margin: margin)
        let columns = DriveGridMetrics.columnCount(contentWidth: effectiveWidth, textScale: textScale)
        let titleWidth = DriveGridMetrics.tileTitleWidth(gridWidth: effectiveWidth, textScale: textScale)
        let rowReserves = state.rowReservesSecondTitleLine(for: entries, columns: columns, tileTitleWidth: titleWidth, textScale: textScale)
        return LazyVGrid(columns: [GridItem(.adaptive(minimum: minimum, maximum: maximum), spacing: DriveGridMetrics.spacing, alignment: .top)], alignment: .leading,
                         spacing: DriveGridMetrics.rowSpacing) {
            ForEach(entries) { entry in
                let item = state.itemData(for: entry)
                let order = state.order(of: entry)
                let rowIndex = order / columns
                let reserveTitleLines = rowIndex < rowReserves.count ? rowReserves[rowIndex] : false
                DriveGridTile(item: item, picture: state.pictureModel(for: entry, order: order),
                              folderPicture: state.folderPictureModel(for: entry), context: context(for: item, in: entries, compact: compact),
                              reserveTitleLines: reserveTitleLines,
                              onAppearEntry: { state.entryAppeared(entry.id) }, onDisappearEntry: { state.entryDisappeared(entry.id) })
                    .contextMenu { itemMenu(item, in: entries) }
                    .focused($focusedItem, equals: entry.id)
                    .onAppear { if pendingFocus.value == entry.id { focusedItem = entry.id; pendingFocus.value = nil } }
            }
        }
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }, action: { gridWidth.update($0, fallback: fallbackWidth) })
        .padding(.horizontal, -FlayerSpace.xs)
        .padding(.top, FlayerSpace.lg)
        .onDisappear { gridWidth.clearWithoutPublishing() }
        .focusSection()
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
            let currentWidth = DriveGridMetrics.effectiveGridWidth(measuredGridWidth: gridWidth.width, viewportWidth: viewportWidth, margin: margin)
            return moveFocus(press, in: entries, columns: DriveGridMetrics.columnCount(contentWidth: currentWidth, textScale: textScale), scroll: scroll)
        }
        .onKeyPress(keys: [.delete], phases: .down) { press in
            guard press.modifiers.isEmpty else { return .ignored }
            return perform(.backspace) ? .handled : .ignored
        }
        .background { if browserIsActive { selectAllShortcut(entries) } }
    }

    private func list(_ entries: [NetworkShareEntry], compact: Bool, scroll: FlayerScrollProxy) -> some View {
        LazyVStack(spacing: FlayerSpace.xxs) {
            ForEach(entries) { entry in
                let item = state.itemData(for: entry)
                DriveListRow(item: item, picture: state.pictureModel(for: entry, order: state.order(of: entry)),
                             folderPicture: state.folderPictureModel(for: entry), context: context(for: item, in: entries, compact: compact),
                             onAppearEntry: { state.entryAppeared(entry.id) }, onDisappearEntry: { state.entryDisappeared(entry.id) })
                    .contextMenu { itemMenu(item, in: entries) }
                    .focused($focusedItem, equals: entry.id)
                    .onAppear { if pendingFocus.value == entry.id { focusedItem = entry.id; pendingFocus.value = nil } }
            }
        }
        .focusSection()
        .onKeyPress(keys: [.upArrow, .downArrow]) { press in moveFocus(press, in: entries, columns: 1, scroll: scroll) }
        .onKeyPress(keys: [.delete], phases: .down) { press in
            guard press.modifiers.isEmpty else { return .ignored }
            return perform(.backspace) ? .handled : .ignored
        }
        .background { if browserIsActive { selectAllShortcut(entries) } }
    }

    /// An arrow key in the grid or the list: ⌘↓ opens the focused item, the arrows move the focus (and scroll it into view).
    private func moveFocus(_ press: KeyPress, in entries: [NetworkShareEntry], columns: Int, scroll: FlayerScrollProxy) -> KeyPress.Result {
        guard !entries.isEmpty else { return .ignored }
        guard let current = pendingFocus.value ?? focusedItem, let index = entries.firstIndex(where: { $0.id == current }) else {
            guard press.modifiers.isEmpty, let start = DriveKeyboard.startIndex(rememberedID: state.focusedID, in: entries.map(\.id)) else { return .ignored }
            let id = entries[start].id
            pendingFocus.value = id
            withAnimation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion)) { scroll.scrollTo(id) }
            focusedItem = id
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
        let id = entries[next].id
        pendingFocus.value = id
        withAnimation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion)) { scroll.scrollTo(id) }
        focusedItem = id
        return .handled
    }

    /// ⌘A selects every video shown, while the filter field is empty (in a field with text it selects the text).
    @ViewBuilder private func selectAllShortcut(_ entries: [NetworkShareEntry]) -> some View {
        if state.filter.isEmpty {
            Button("") { state.selectAll(in: entries) }
                .keyboardShortcut("a", modifiers: .command)
                .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
        }
    }

    private func context(for item: DriveItemData, in entries: [NetworkShareEntry], compact: Bool) -> DriveItemContext {
        DriveItemContext(
            seed: DriveGeneratedLabel.seed(seriesTitle: state.folderSeriesTitle, folderName: state.path.last?.title ?? ""),
            isSelected: state.itemSelection.contains(item.id), isFocused: focusedItem == item.id, historyOn: store.value.persistHistory, mediaIsOpen: session.hasMedia, narrow: compact,
            hoveredOverride: state.snapshotHovered == item.id ? true : nil,
            click: { command, shift, count, fromMouse in
                state.click(item.entry, command: command, shift: shift, clickCount: count, in: entries, mediaIsOpen: session.hasMedia, fromMouse: fromMouse)
            },
            play: { state.playQueue(item.entry, queue: entries, fromStart: false) },
            showDetail: state.openDetail == nil ? nil : { state.openDetail?(item.entry) },
            toggleWatched: { state.mark([item.entry], watched: item.phase != .watched) },
            keyPress: { chord in perform(chord, on: item, in: entries) },
            onSpace: { if host == .overlay, session.hasMedia { session.togglePlay() } })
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
        state.runContextAction(action, entry: item.entry, in: entries, mediaIsOpen: session.hasMedia, hooks: hooks)
    }

    private static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // MARK: Jellyfin / Emby: today's poster grid inside the page

    @ViewBuilder private var libraryGrid: some View {
        if state.driveIssue == nil, state.error == nil { NASLibraryGrid(state: state) }
    }

    // MARK: Footnote (2.7)

    @ViewBuilder private func pinnedFootnote(margin: CGFloat) -> some View {
        if let text = DriveFootnote.text(provider: state.visibleFootnote, status: state.pictureStatus,
                                         showsDone: state.showsReadingDone, driveID: state.currentFolderRef?.source.driveID) {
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

// MARK: - Source card

/// One source of the root page: a symbol tile, the name and a status line; the card of `FlayerActionCard`'s horizontal recipe.
struct DriveSourceCard: View {
    let item: DriveSourceItem
    let open: () -> Void
    var manage: (() -> Void)?
    var disconnect: (() -> Void)?

    @StateObject private var hovering = FlayerLocal(false)
    @Environment(\.flayerHoverOverride) private var hoverOverride
    @Environment(\.flayerReduceMotion) private var reduceMotion

    private var isHovering: Bool { hoverOverride ?? hovering.value }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: FlayerRadius.md, style: .continuous) }

    var body: some View {
        Button(action: open) {
            HStack(spacing: FlayerMetrics.actionCardGap) {
                Image(systemName: item.symbol)
                    .font(.flayerGlyph(FlayerMetrics.actionIconSymbolSize))
                    .foregroundStyle(FlayerPalette.accent)
                    .frame(width: FlayerMetrics.actionIconTile, height: FlayerMetrics.actionIconTile)
                    .background(RoundedRectangle(cornerRadius: FlayerRadius.iconTile, style: .continuous).fill(FlayerPalette.selectedFill))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                    Text(item.title).flayerFont(.cardTitle).foregroundStyle(FlayerPalette.textPrimary).lineLimit(1).truncationMode(.tail)
                    statusLine
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, FlayerMetrics.actionCardPaddingVertical)
            .padding(.horizontal, FlayerMetrics.actionCardPaddingHorizontal)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(shape.fill(isHovering ? FlayerPalette.fillHover : FlayerPalette.quietFill))
            .contentShape(shape)
        }
        .buttonStyle(FlayerPressStyle(focusShape: .rounded(FlayerRadius.md))).focusEffectDisabled()
        .onHover { hovering.value = $0 }
        .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: isHovering)
        .help(item.title)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.title)
        .accessibilityValue(statusText)
        .contextMenu {
            if let disconnect { Button(FL("断开"), action: disconnect) }
            if let manage { Button(FL("在设置中管理…"), action: manage) }
        }
    }

    private var statusText: String {
        switch item.status {
        case .browsable: return FL("可以浏览")
        case .starting: return FL("正在启动…")
        case .attention(let text): return text
        case .needsConnect: return FL("点按以连接")
        }
    }

    @ViewBuilder private var statusLine: some View {
        switch item.status {
        case .starting:
            HStack(spacing: FlayerSpace.xs) {
                ProgressView().controlSize(.mini)
                Text(FL("正在启动…")).lineLimit(1)
            }
            .flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
        case .attention(let text):
            HStack(spacing: FlayerSpace.xs) {
                Image(systemName: "exclamationmark.triangle.fill").accessibilityHidden(true)
                Text(text).lineLimit(1).truncationMode(.tail)
            }
            .flayerFont(.cardCaption).foregroundStyle(FlayerPalette.warning)
        default:
            Text(statusText).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1)
        }
    }
}

// MARK: - Skeleton

/// Eight blocks in the geometry of the layout that will replace them (spec 2.6): a 16:9 picture or a 128 x 72 thumbnail, and two bars of
/// 60 % and 40 % of the text width. Static: nothing moves.
struct DriveSkeleton: View {
    let layout: DriveBrowserLayout
    var compact = false
    @Environment(\.flayerTextScale) private var textScale

    var body: some View {
        switch layout {
        case .grid:
            let minimum = DriveGridMetrics.minimumTileWidth * textScale
            let maximum = max(DriveGridMetrics.maximumTileWidth, minimum * 1.45)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: minimum, maximum: maximum), spacing: DriveGridMetrics.spacing, alignment: .top)],
                      alignment: .leading, spacing: DriveGridMetrics.rowSpacing) {
                ForEach(0..<8, id: \.self) { _ in
                    VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                        RoundedRectangle(cornerRadius: FlayerRadius.sm, style: .continuous).fill(FlayerPalette.quietFill).aspectRatio(16 / 9, contentMode: .fit)
                        SkeletonBar(fraction: 0.6)
                        SkeletonBar(fraction: 0.4)
                    }
                    .padding(FlayerSpace.xs)
                }
            }
            .padding(.horizontal, -FlayerSpace.xs)
            .accessibilityHidden(true)
        case .list:
            let thumbnail = DriveGridMetrics.thumbnailSize(narrow: compact)
            VStack(spacing: FlayerSpace.xxs) {
                ForEach(0..<8, id: \.self) { _ in
                    HStack(spacing: FlayerSpace.md) {
                        RoundedRectangle(cornerRadius: FlayerRadius.xs, style: .continuous).fill(FlayerPalette.quietFill)
                            .frame(width: thumbnail.width, height: thumbnail.height)
                        VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                            SkeletonBar(fraction: 0.6)
                            SkeletonBar(fraction: 0.4)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.vertical, FlayerSpace.sm).padding(.horizontal, FlayerSpace.sm)
                }
            }
            .accessibilityHidden(true)
        }
    }
}

private struct SkeletonBar: View {
    let fraction: CGFloat

    var body: some View {
        GeometryReader { proxy in
            RoundedRectangle(cornerRadius: FlayerRadius.xxs, style: .continuous).fill(FlayerPalette.quietFill)
                .frame(width: proxy.size.width * fraction)
        }
        .frame(height: 10)
    }
}
