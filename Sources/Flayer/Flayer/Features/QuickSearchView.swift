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
    @StateObject private var window = FlayerDialogWindowHolder()

    var body: some View {
        let options = session.ui.options
        let results = state.results(session: session)
        RoomListScreen(close: close) { frame in
            VStack(alignment: .leading, spacing: 0) {
                searchRow(frame: frame, results: results)
                VStack(alignment: .leading, spacing: FlayerSpace.xs) {
                    // The categories are one line of words; it scrolls where the window is too narrow for all of them.
                    if options.quickSearchLeftPane {
                        RoomWords(items: FlayerQuickSearchScope.allCases.map { RoomWord(id: $0, title: $0.title) },
                                  selection: Binding(get: { state.scope }, set: { state.scope = $0; state.selection = 0 }), style: .small,
                                  clicked: typeOn)
                            .flayerLayoutProbe("quickSearch.scopes")
                    }
                    RoomFinderList(selection: results.indices.contains(state.selection) ? results[state.selection].id : nil) {
                        if results.isEmpty { RoomFinderNote(title: FL("没有匹配的\(state.scope.title)")) }
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(results.enumerated()), id: \.element.id) { index, item in
                                // The detail is the trailing text and gives way to the title (D6): it takes at most 45 % of the row and at
                                // least 120 pt, and is left out of a row whose title would be cut for it. A path, an address or a
                                // hint that is the same on every row of a category is one line (a path cut in the middle, a hint at its
                                // end); only a hint that differs per row may take two. The whole text is the tooltip and, for the
                                // selected row, the preview beside the list.
                                QuickSearchRow(item: item, action: {
                                    state.selection = index
                                    activate(results)
                                })
                                .flayerFullText(item.subtitle)
                                .frame(minHeight: options.quickSearchLargeItems ? FlayerMetrics.quickSearchLargeRow : 0)
                                .id(item.id)
                                .roomBeamRow(item.id)
                            }
                        }
                    }
                }
                .padding(.top, RoomMetrics.finderTop - RoomMetrics.scrollFadeEnd)
                .roomRise()
            }
            .environment(\.roomFrame, frame)
        } aside: { width in
            if options.quickSearchRightPane, options.quickSearchPreview, results.indices.contains(state.selection) {
                QuickSearchPreview(item: results[state.selection], width: width)
            }
        }
        .background { FlayerDialogWindowReader(holder: window) }
        .takesKeys($focused)
        .onAppear {
            state.scope = initialScope
            state.load(session: session)
        }
        .onChange(of: state.query) { state.selection = 0 }
    }

    private func close() { session.ui.overlay = .none }

    /// A click on a category leaves the keyboard with the field. The field selects its whole text when it gets the keyboard back, and the
    /// next letter would replace what was typed: the insertion point goes to the end instead.
    private func typeOn() {
        focused = true
        DispatchQueue.main.async { [window] in
            guard let editor = window.window?.firstResponder as? NSTextView, editor.isFieldEditor, !editor.hasMarkedText() else { return }
            editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
        }
    }

    private func searchRow(frame: RoomLayout.Frame, results: [QuickSearchItem]) -> some View {
        RoomSearchBox(frame: frame, isEmpty: state.query.isEmpty, clear: { state.query = ""; focused = true }, close: close) {
            TextField(FL("在\(state.scope.title)中搜索"), text: $state.query)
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
        } extras: {
            Text(FL("\(results.count) 项"))
        }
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

/// One result row: the symbol, the title and the hint (D6), laid out by `QuickSearchTitleHintLayout`. The list it stands in draws the
/// band of light.
struct QuickSearchRow: View {
    let item: QuickSearchItem
    let action: () -> Void

    /// The row's padding on both sides, the symbol and the gap after it.
    private static let chrome = RoomMetrics.beamLead * 2 + FlayerSpace.control + FlayerMetrics.rowGlyph

    private var detail: String? { item.subtitle.flatMap { $0.isEmpty ? nil : $0 } }

    var body: some View {
        Button(action: action) {
            HStack(spacing: FlayerSpace.control) {
                // A command without a symbol of its own has an empty one: nothing is drawn and the space stays.
                Group {
                    if item.symbol.isEmpty {
                        Color.clear
                    } else {
                        Image(systemName: item.symbol)
                            .font(.flayerGlyph(FlayerMetrics.rowSymbolSize))
                            .foregroundStyle(FlayerPalette.textSecondary)
                    }
                }
                    .frame(width: FlayerMetrics.rowGlyph, height: FlayerMetrics.rowGlyph)
                    .flayerLayoutProbe("quickSearch.symbol.\(item.id)")
                    .accessibilityHidden(true)
                content
            }
            .padding(.horizontal, RoomMetrics.beamLead)
            .frame(maxWidth: .infinity, minHeight: RoomMetrics.lineHeight, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(RoomMetrics.beamRadius))).focusEffectDisabled()
    }

    private var title: some View {
        Text(item.title).flayerFont(.roomLine).foregroundStyle(FlayerPalette.textPrimary)
            .lineLimit(1).truncationMode(.middle)
    }

    @ViewBuilder private var content: some View {
        if let detail {
            let oneLine = item.subtitleIsPath || item.subtitleIsUniform
            ViewThatFits(in: .horizontal) {
                QuickSearchTitleHintLayout(chrome: Self.chrome) {
                    title
                    Text(detail).flayerFont(.roomCaption).foregroundStyle(FlayerPalette.textSecondary)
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
    let width: CGFloat
    @StateObject private var image = FlayerLocal<NSImage?>(nil)

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.control) {
            // A command without a symbol has nothing to show here (and no file to picture): no plate at all.
            if !item.symbol.isEmpty {
                Group {
                    if let picture = image.value {
                        let shape = RoundedRectangle(cornerRadius: RoomMetrics.stillRadius, style: .continuous)
                        Image(nsImage: picture).resizable().aspectRatio(contentMode: .fit).clipShape(shape).flayerShadow(.roomStillCurrent)
                    } else {
                        Image(systemName: item.symbol).font(.flayerGlyph(FlayerMetrics.quickSearchPreviewGlyph)).foregroundStyle(FlayerPalette.textTertiary)
                    }
                }
                .frame(width: width, height: FlayerMetrics.previewPlateHeight, alignment: .bottomLeading)
                .accessibilityHidden(true)
                .flayerLayoutProbe("quickSearch.preview.plate")
            }
            Text(item.title).flayerFont(.roomButton).foregroundStyle(FlayerPalette.textPrimary).lineLimit(3)
                .flayerLayoutProbe("quickSearch.preview.title")
            if let subtitle = item.subtitle {
                Text(subtitle).flayerFont(.roomCaption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(4)
            }
        }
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
                                symbol: item.entry.symbolName ?? "") { s in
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
