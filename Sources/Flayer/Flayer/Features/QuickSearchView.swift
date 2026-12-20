import SwiftUI

/// 简索: one navigator over files, subtitles, albums, addresses, remote
/// locations, bookmarks, menus, live rooms and the current playlist.
struct QuickSearchView: View {
    static func showsURL(_ url: URL, vodEnabled: Bool) -> Bool {
        vodEnabled || (url.scheme?.lowercased() != VodURLCodec.scheme && !VodURLCodec.isVodURL(url))
    }

    @MainActor
    static func seekBookmark(_ mark: FlayerBookmark, on session: FlayerSession) {
        session.controller.seek(.absolute(mark.time))
    }
    let session: FlayerSession
    let initialScope: FlayerQuickSearchScope
    @StateObject private var state = QuickSearchState()
    @FocusState private var focused: Bool
    @Environment(\.flayerTextScale) private var textScale

    var body: some View {
        GeometryReader { proxy in
            panel(in: proxy.size).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func panel(in size: CGSize) -> some View {
        let options = session.ui.options
        let results = state.results(session: session)
        // The category column is as wide as its widest category in the language in use (G6).
        let scopeWidth = QuickSearchLayout.scopeWidth(titles: FlayerQuickSearchScope.allCases.map(\.title), textScale: textScale)
        let layout = QuickSearchLayout.make(availableWidth: size.width, availableHeight: size.height - FlayerMetrics.overlayEdgeInset * 2,
                                            scopeWidth: scopeWidth, wantsScope: options.quickSearchLeftPane,
                                            wantsPreview: options.quickSearchRightPane && options.quickSearchPreview && results.indices.contains(state.selection))
        return HStack(spacing: 0) {
            if layout.showsScope {
                VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                    ForEach(FlayerQuickSearchScope.allCases) { scope in
                        // A category name wraps onto a second line instead of being cut in the middle.
                        FlayerWrapRow(title: scope.title, symbol: scope.symbol, isSelected: scope == state.scope) {
                            state.scope = scope; state.selection = 0
                        }
                    }
                    Spacer()
                }
                .padding(FlayerSpace.sm)
                .frame(width: scopeWidth)
                Divider().overlay(FlayerPalette.hairline)
            }
            VStack(spacing: 0) {
                HStack(spacing: FlayerSpace.sm) {
                    Image(systemName: "magnifyingglass").flayerFont(size: FlayerMetrics.overlaySearchGlyph, weight: .medium).foregroundStyle(FlayerPalette.textTertiary)
                    TextField(FL("在\(state.scope.title)中搜索"), text: $state.query)
                        .textFieldStyle(.plain)
                        .flayerFont(size: FlayerMetrics.overlaySearchText, weight: .regular)
                        .foregroundStyle(FlayerPalette.textPrimary)
                        .focused($focused)
                        .onSubmit { if !FlayerInputOwnership.composingForCurrentEvent { activate(results) } }
                        .onKeyPress(.downArrow) {
                            guard !FlayerInputOwnership.composingForCurrentEvent else { return .ignored }
                            state.selection = min(state.selection + 1, max(results.count - 1, 0)); return .handled
                        }
                        .onKeyPress(.upArrow) {
                            guard !FlayerInputOwnership.composingForCurrentEvent else { return .ignored }
                            state.selection = max(state.selection - 1, 0); return .handled
                        }
                    Text(FL("\(results.count) 项")).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textTertiary)
                }
                .padding(.horizontal, FlayerSpace.pill)
                .frame(minHeight: FlayerMetrics.quickSearchSearchHeight)
                Divider().overlay(FlayerPalette.hairline)
                FlayerScrollView {
                    LazyVStack(spacing: FlayerSpace.xxs) {
                        ForEach(Array(results.enumerated()), id: \.element.id) { index, item in
                            // The detail is the trailing text and gives way to the title (D6): it takes at most 45 % of the row and at
                            // least 120 pt, and is left out of a row whose title would be cut for it. A path, an address or a
                            // hint that is the same on every row of a category is one line (a path cut in the middle, a hint at its
                            // end); only a hint that differs per row may take two. The whole text is the tooltip and, for the
                            // selected row, the preview pane.
                            QuickSearchRow(item: item, isSelected: index == state.selection, action: {
                                state.selection = index
                                activate(results)
                            })
                            .flayerFullText(item.subtitle)
                            .frame(minHeight: options.quickSearchLargeItems ? FlayerMetrics.quickSearchLargeRow : 0)
                        }
                    }
                    .padding(FlayerSpace.gap)
                }
                // An empty pane is not a row in the list: outside the scroll view it fills the pane, and the large block shows when
                // the pane is at least 480 x 320.
                .overlay {
                    if results.isEmpty {
                        FlayerEmptyState(symbol: state.scope.symbol, title: FL("没有匹配的\(state.scope.title)"), scale: .adaptive)
                    }
                }
            }
            .frame(minWidth: layout.mainMinWidth)
            if layout.showsPreview {
                Divider().overlay(FlayerPalette.hairline)
                QuickSearchPreview(item: results[state.selection]).frame(width: FlayerMetrics.quickSearchPreviewWidth)
            }
        }
        .frame(height: layout.height)
        .flayerGlass(.chrome, cornerRadius: FlayerRadius.panel, reading: true)
        .flayerShadow(.popover)
        .defaultFocus($focused, true)
        .onAppear {
            state.scope = initialScope
            state.load(session: session)
            focused = true
        }
        .onChange(of: state.query) { state.selection = 0 }
    }

    private func activate(_ results: [QuickSearchItem]) {
        guard results.indices.contains(state.selection) else { return }
        let item = results[state.selection]
        session.ui.overlay = .none
        item.action(session)
    }
}

struct QuickSearchItem: Identifiable {
    let id: String
    let title: String
    var subtitle: String?
    /// The subtitle is a path, an address or a file name (the user's data): one line, cut in the middle. Otherwise it is a hint of the
    /// interface: one line when it is the same on every row (`subtitleIsUniform`) or a menu breadcrumb, which the title already
    /// completes, else up to two lines, cut at the end.
    var subtitleIsPath = false
    /// The hint is the same sentence on every row of its category (the live platforms, the folder of the subtitles): one line, cut at
    /// its end, instead of two lines repeated down the list (D6). Also set for a hint whose row would otherwise be taller than its
    /// neighbours in the same category (the menu breadcrumb, the remote category's two rows), so that a category keeps one row height.
    var subtitleIsUniform = false
    var symbol: String
    var previewURL: URL?
    var action: @MainActor (FlayerSession) -> Void
}

/// One result row: the symbol, the title and the hint (D6). It is `FlayerRow`'s plate with the title and the hint laid out by
/// `QuickSearchTitleHintLayout`, which a `FlayerRow` accessory cannot do because it does not know the title's width.
struct QuickSearchRow: View {
    let item: QuickSearchItem
    let isSelected: Bool
    let action: () -> Void
    @StateObject private var hovering = FlayerLocal(false)
    @Environment(\.flayerHoverOverride) private var hoverOverride

    /// The row's padding on both sides, the symbol and the gap after it.
    private static let chrome = FlayerSpace.control * 3 + FlayerMetrics.rowGlyph

    private var isHovering: Bool { hoverOverride ?? hovering.value }
    private var detail: String? { item.subtitle.flatMap { $0.isEmpty ? nil : $0 } }

    var body: some View {
        Button(action: action) {
            HStack(spacing: FlayerSpace.control) {
                Image(systemName: item.symbol)
                    .font(.flayerGlyph(FlayerMetrics.rowSymbolSize))
                    .foregroundStyle(isSelected ? AnyShapeStyle(FlayerPalette.accent) : AnyShapeStyle(FlayerPalette.textSecondary))
                    .frame(width: FlayerMetrics.rowGlyph, height: FlayerMetrics.rowGlyph)
                    .accessibilityHidden(true)
                content
            }
            .padding(.horizontal, FlayerSpace.control)
            .frame(maxWidth: .infinity, minHeight: FlayerMetrics.rowHeight, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: FlayerRadius.control, style: .continuous)
                .fill(isSelected ? AnyShapeStyle(FlayerPalette.selectedFill) : (isHovering ? AnyShapeStyle(FlayerPalette.quietFill) : AnyShapeStyle(Color.clear))))
            .contentShape(Rectangle())
        }
        .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(FlayerRadius.control))).focusEffectDisabled()
        .onHover { hovering.value = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var title: some View {
        Text(item.title).flayerFont(.rowLabel, emphasized: isSelected).foregroundStyle(FlayerPalette.textPrimary)
            .lineLimit(1).truncationMode(.middle)
    }

    @ViewBuilder private var content: some View {
        if let detail {
            let oneLine = item.subtitleIsPath || item.subtitleIsUniform
            ViewThatFits(in: .horizontal) {
                QuickSearchTitleHintLayout(chrome: Self.chrome) {
                    title
                    Text(detail).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
                        .lineLimit(oneLine ? 1 : 2).truncationMode(item.subtitleIsPath ? .middle : .tail)
                        .multilineTextAlignment(.trailing)
                }
                title.frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            title.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// The title at its one-line width and the hint in the column that is left (`FlayerFit.hintColumnWidth`), as `FlayerTitleHintLayout`
/// does, but the height follows the hint at the width it is given, so that a hint of two lines makes its row taller instead of
/// overflowing it. Its ideal width is the title plus the least hint column, which lets `ViewThatFits` drop the hint when the title
/// would be cut.
private struct QuickSearchTitleHintLayout: Layout {
    var spacing: CGFloat = FlayerSpace.md
    /// What the row takes besides this layout (the plate's padding, the symbol and its gap): the 45 % of D6 is a share of the whole
    /// row, not of what is left of it, so that a hint that is a fixed sentence of a short language keeps its whole line.
    var chrome: CGFloat = 0

    private func hintWidth(title: CGSize, hint: CGSize, available: CGFloat) -> CGFloat {
        min(FlayerFit.hintColumnWidth(titleWidth: title.width, hintWidth: hint.width, available: available + chrome, spacing: spacing + chrome)
            ?? FlayerFit.hintMinimumWidth, hint.width)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let title = subviews[0].sizeThatFits(.unspecified), hint = subviews[1].sizeThatFits(.unspecified)
        guard let width = proposal.width else {
            return CGSize(width: title.width + spacing + FlayerFit.hintMinimumWidth, height: max(title.height, hint.height))
        }
        let hintHeight = subviews[1].sizeThatFits(ProposedViewSize(width: hintWidth(title: title, hint: hint, available: width), height: nil)).height
        return CGSize(width: width, height: max(title.height, hintHeight))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let title = subviews[0].sizeThatFits(.unspecified), hint = subviews[1].sizeThatFits(.unspecified)
        let shown = hintWidth(title: title, hint: hint, available: bounds.width)
        let titleWidth = max(min(title.width, bounds.width - spacing - shown), 0)
        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(width: titleWidth, height: nil))
        subviews[1].place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing, proposal: ProposedViewSize(width: shown, height: nil))
    }
}

private struct QuickSearchPreview: View {
    let item: QuickSearchItem
    @StateObject private var image = FlayerLocal<NSImage?>(nil)

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.control) {
            ZStack {
                RoundedRectangle(cornerRadius: FlayerRadius.sm, style: .continuous).fill(FlayerPalette.quietFill)
                if let picture = image.value {
                    Image(nsImage: picture).resizable().aspectRatio(contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: FlayerRadius.sm, style: .continuous))
                } else {
                    Image(systemName: item.symbol).font(.flayerGlyph(FlayerMetrics.actionIconSymbolSize))
                        .foregroundStyle(FlayerPalette.accent)
                        .frame(width: FlayerMetrics.actionIconTile, height: FlayerMetrics.actionIconTile)
                        .background(RoundedRectangle(cornerRadius: FlayerRadius.iconTile, style: .continuous).fill(FlayerPalette.selectedFill))
                }
            }
            .frame(height: FlayerMetrics.previewPlateHeight)
            Text(item.title).flayerFont(.cardTitle).foregroundStyle(FlayerPalette.textPrimary).lineLimit(3)
            if let subtitle = item.subtitle {
                Text(subtitle).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(4)
            }
            Spacer()
        }
        .padding(FlayerSpace.md)
        .task(id: item.id) {
            image.value = nil
            if let url = item.previewURL {
                let picture = await FlayerThumbnailCache.shared.image(for: url, width: 360)
                guard !Task.isCancelled else { return }   // the selection moved on
                image.value = picture
            }
        }
    }
}

@MainActor
final class QuickSearchState: ObservableObject {
    @Published var scope: FlayerQuickSearchScope = .files
    @Published var query = ""
    @Published var selection = 0
    private var recent: [LibraryItem] = []
    private var history: [LibraryHistoryEntry] = []
    private var libraryBookmarks: [LibraryBookmark] = []
    @Published private var nearbySubtitles: [URL] = []

    func load(session: FlayerSession) {
        let library = session.controller.library
        recent = library.recent(limit: 200)
        history = library.historyEntries(limit: 300)
        libraryBookmarks = recent.prefix(40).flatMap { library.bookmarks(for: $0.url) }
        if let media = session.model.media?.sourceURL, media.isFileURL {
            // The listing runs off the main actor; the subtitle scope fills in when it arrives.
            Task { @MainActor [weak self] in
                let found = await Task.detached(priority: .userInitiated) { Self.subtitles(besides: media) }.value
                self?.nearbySubtitles = found
            }
        }
    }

    nonisolated private static func subtitles(besides media: URL) -> [URL] {
        let folder = media.deletingLastPathComponent()
        let extensions: Set<String> = ["srt", "ass", "ssa", "vtt", "sub", "idx", "smi", "sami", "sup", "lrc", "ttml", "xml", "mpl", "txt"]
        return ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { extensions.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    func results(session: FlayerSession) -> [QuickSearchItem] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let key = FlayerL10n.searchKey(q)
        // Names and titles are the user's own data: compared without regard to case, diacritics and character width.
        func matches(_ text: String) -> Bool { q.isEmpty || FlayerL10n.searchKey(text).contains(key) }
        switch scope {
        case .files:
            let items = q.isEmpty ? recent : session.controller.library.searchResults(q, limit: 200)
            return items.filter { $0.url.isFileURL }.map { item in
                QuickSearchItem(id: "f\(item.id)-\(item.url.path)", title: item.title.isEmpty ? item.url.lastPathComponent : item.title,
                                subtitle: (item.url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath, subtitleIsPath: true, symbol: "film", previewURL: item.url) { s in
                    s.openFiles([item.url])
                }
            }
        case .subtitles:
            return nearbySubtitles.filter { matches($0.lastPathComponent) }.map { url in
                QuickSearchItem(id: "s" + url.path, title: url.lastPathComponent, subtitle: FL("当前媒体所在文件夹"), subtitleIsUniform: true, symbol: "captions.bubble") { s in
                    Task { try? await s.controller.addExternalTrack(url, kind: .subtitle) }
                }
            }
        case .albums:
            return session.controller.library.playlists.filter { matches($0.name) }.map { album in
                QuickSearchItem(id: "a\(album.id)", title: album.name, subtitle: album.path?.path, subtitleIsPath: true, symbol: "square.stack") { s in
                    s.selectedAlbumID = album.id
                    let sources = s.controller.library.loadPlaylistItems(id: album.id)
                    guard let first = sources.first else { s.ui.showOSD(FL("专辑为空"), symbol: "square.stack"); return }
                    s.controller.playlist.load(sources: sources)
                    s.open(.init(source: .url(first.url)))
                }
            }
        case .addresses, .remote, .live:
            let vodEnabled = (session.attachedPreferences ?? FlayerPreferencesStore.shared).value.vodEnabled
            let remoteSchemes: Set<String> = ["ftp", "dav", "davs", "webdav", "webdavs", "smb", "sftp", "nfs"]
            let entries = history.filter { entry in
                guard !entry.url.isFileURL, QuickSearchView.showsURL(entry.url, vodEnabled: vodEnabled),
                      matches(entry.url.absoluteString + entry.title) else { return false }
                let scheme = entry.url.scheme?.lowercased() ?? ""
                switch scope {
                case .remote: return remoteSchemes.contains(scheme)
                case .live: return session.liveDetector.detect(entry.url) != nil
                default: return !remoteSchemes.contains(scheme)
                }
            }
            var seen = Set<String>()
            var items = entries.filter { seen.insert($0.url.absoluteString).inserted }.map { entry in
                let isDrive = RemoteDriveRegistry.live.owns(entry.url)
                let title = entry.title.isEmpty
                    ? (isDrive ? TitleDetailFormat.fileName(of: entry.url) : (entry.url.host ?? entry.url.absoluteString))
                    : entry.title
                let subtitle = isDrive ? RemoteDriveRegistry.live.sourceLabel(for: entry.url) : entry.url.absoluteString
                return QuickSearchItem(id: "u" + entry.url.absoluteString, title: title,
                                       subtitle: subtitle, subtitleIsPath: !isDrive, symbol: scope.symbol) { s in
                    s.open(.init(source: .url(entry.url)))
                }
            }
            if scope == .live {
                items += session.liveDetector.supportedPlatforms.filter { matches($0.displayName) }.map { platform in
                    QuickSearchItem(id: "p" + platform.id, title: platform.displayName, subtitle: FL("粘贴该平台直播间网址即可原生播放"), subtitleIsUniform: true, symbol: "dot.radiowaves.left.and.right") { s in
                        s.presentLive()
                    }
                }
            }
            if scope == .remote {
                items.insert(QuickSearchItem(id: "connect", title: FL("连接到 FTP / WebDAV / HTTP 地址…"), subtitle: FL("例如 davs://nas.local/影片/"), subtitleIsPath: true, symbol: "plus.circle") { s in
                    s.presentURL()
                }, at: 0)
                items.insert(QuickSearchItem(id: "nas", title: FL("浏览 SMB / Jellyfin / Emby…"), subtitle: FL("NAS 共享与媒体服务器"), subtitleIsUniform: true, symbol: "server.rack") { s in
                    s.presentDriveBrowser()
                }, at: 1)
            }
            return items
        case .bookmarks:
            let current = session.model.bookmarks.map { mark in
                QuickSearchItem(id: "cb\(mark.id)", title: mark.title, subtitle: FL("当前媒体 · \(FlayerFormat.time(mark.time))"), symbol: "bookmark.fill") { s in
                    QuickSearchView.seekBookmark(mark, on: s)
                }
            }
            let vodEnabled = (session.attachedPreferences ?? FlayerPreferencesStore.shared).value.vodEnabled
            let stored = libraryBookmarks.filter { QuickSearchView.showsURL($0.url, vodEnabled: vodEnabled) && matches($0.title + $0.url.lastPathComponent) }.map { mark in
                QuickSearchItem(id: "lb\(mark.id)", title: mark.title.isEmpty ? FlayerFormat.time(mark.time) : mark.title,
                                subtitle: "\(mark.url.lastPathComponent) · \(FlayerFormat.time(mark.time))", subtitleIsPath: true, symbol: "bookmark", previewURL: mark.url) { s in
                    s.open(.init(source: .url(mark.url), startTime: mark.time))
                }
            }
            return current.filter { matches($0.title) } + stored
        case .menus:
            let index = CommandPaletteIndex.items(for: session.commandEntries, actionKey: session.commandActionKey)
            return CommandPaletteIndex.search(query, in: index, recent: []).prefix(80).map { item in
                QuickSearchItem(id: "m" + item.id.rawValue, title: FlayerCommandText.title(item.entry),
                                subtitle: FlayerCommandText.path(item.entry).joined(separator: " › "), subtitleIsUniform: true,
                                symbol: item.entry.symbolName ?? "command") { s in
                    s.perform(item.id)
                }
            }
        case .playing:
            let vodEnabled = (session.attachedPreferences ?? FlayerPreferencesStore.shared).value.vodEnabled
            return session.controller.playlist.items.enumerated().filter {
                QuickSearchView.showsURL($0.element.url, vodEnabled: vodEnabled) && matches($0.element.displayTitle)
            }.map { index, source in
                QuickSearchItem(id: "q" + source.id.uuidString, title: source.displayTitle,
                                subtitle: source.url.isFileURL ? (source.url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath : RemoteDriveRegistry.live.sourceLabel(for: source.url),
                                subtitleIsPath: source.url.isFileURL,
                                symbol: index == session.controller.playlist.currentIndex ? "play.fill" : "film",
                                previewURL: source.url.isFileURL ? source.url : nil) { s in
                    let enabled = (s.attachedPreferences ?? FlayerPreferencesStore.shared).value.vodEnabled
                    guard QuickSearchView.showsURL(source.url, vodEnabled: enabled),
                          s.controller.playlist.item(at: index)?.id == source.id else { return }
                    s.controller.playlist.play(at: index)
                }
            }
        }
    }
}
