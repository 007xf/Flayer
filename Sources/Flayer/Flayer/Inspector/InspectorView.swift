import AppKit
import SwiftUI

/// Offscreen hosting can see native subviews even when SwiftUI does not publish an accessibility tree.
enum PlayerInspectorEntryPoint: String, CaseIterable {
    case skipPoints, midrollRow, midrollStart, midrollEnd, anime4K, seriesTracks, subtitleSync, smartPlaylists

    var probeIdentifier: NSUserInterfaceItemIdentifier { .init("player-inspector." + rawValue) }
}

private struct PlayerInspectorProbeKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var flayerProbeInspectorEntries: Bool {
        get { self[PlayerInspectorProbeKey.self] }
        set { self[PlayerInspectorProbeKey.self] = newValue }
    }
}

private struct PlayerInspectorEntryProbe: ViewModifier {
    let entry: PlayerInspectorEntryPoint
    @Environment(\.flayerProbeInspectorEntries) private var enabled

    func body(content: Content) -> some View {
        content.overlay {
            if enabled {
                Marker(identifier: entry.probeIdentifier)
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }

    private struct Marker: NSViewRepresentable {
        let identifier: NSUserInterfaceItemIdentifier

        func makeNSView(context: Context) -> NSView {
            let view = NSView()
            view.identifier = identifier
            return view
        }

        func updateNSView(_ view: NSView, context: Context) { view.identifier = identifier }
    }
}

extension View {
    /// Attach to the real hosted control, never to the gate's boolean or a parallel test view.
    func inspectorEntryProbe(_ entry: PlayerInspectorEntryPoint) -> some View {
        modifier(PlayerInspectorEntryProbe(entry: entry))
    }
}

/// Right-side glass inspector with icon tabs. It floats over the picture in the on-video family (dark-locked): the
/// player window lays the picture out full-bleed, so docking would change the video view's frame.
struct InspectorView: View {
    let session: FlayerSession
    private var ui: FlayerUIState { session.ui }

    private var tabs: [FlayerInspectorTab] {
        FlayerInspectorTab.allCases.filter { $0 != .live || session.model.live != nil }
    }

    var body: some View {
        @Bindable var ui = session.ui
        VStack(spacing: 0) {
            HStack {
                Text(ui.inspectorTab.title).flayerFont(.title).foregroundStyle(FlayerPalette.textPrimary)
                Spacer()
                FlayerIconButton(symbol: "xmark", label: FL("关闭检查器"), size: FlayerMetrics.inspectorHeaderButton) { ui.inspectorVisible = false }
            }
            .padding(.horizontal, FlayerSpace.pill)
            .padding(.top, FlayerSpace.md)
            .padding(.bottom, FlayerSpace.xs)
            FlayerSegmented(selection: $ui.inspectorTab,
                            items: tabs.map { FlayerSegmentItem(value: $0, title: $0.title, symbol: $0.symbol) },
                            compact: true)
                .padding(.horizontal, FlayerSpace.control)
                .padding(.vertical, FlayerSpace.control)
            Divider().overlay(FlayerPalette.hairline)
            ScrollViewReader { proxy in
                FlayerScrollView {
                    Group {
                        // Lazy only for the playlist: a long thumbnail list must not build (and fetch posters for) every row at once.
                        // The other tabs are short and laid out in full, so no row is left unrealised below a group.
                        if ui.inspectorTab == .playlist {
                            LazyVStack(alignment: .leading, spacing: FlayerSpace.xxs) { tabContent }
                        } else {
                            VStack(alignment: .leading, spacing: FlayerSpace.xxs) { tabContent }
                        }
                    }
                    .padding(.horizontal, FlayerSpace.md)
                    .padding(.bottom, FlayerSpace.lg)
                }
                // Automatic: the system's "Show scroll bars" decides, and a long list shows that more follows.
                .scrollIndicators(.automatic)
                // Photograph the target section, not the geometry controls or the chapters above it.
                .defaultScrollAnchor(session.snapshotVodAnime4K != nil || session.snapshotVodSkipPoints != nil ? .bottom : nil, for: .initialOffset)
                .onChange(of: ui.inspectorScrollTarget, initial: true) { _, target in
                    guard target == .vodSkipPoints else { return }
                    ui.inspectorScrollTarget = nil
                    if ui.inspectorTab == .chapters && PlayerInspectorGates(session: session).skipPoints {
                        proxy.scrollTo("vod-skip-points", anchor: .top)
                    }
                }
            }
        }
        .flayerGlass(.clear, cornerRadius: FlayerRadius.panel, reading: true)
        .flayerShadow(.panel)
    }

    @ViewBuilder private var tabContent: some View {
        switch session.ui.inspectorTab {
        case .playlist: PlaylistTab(session: session, playlist: session.controller.playlist)
        case .chapters: ChaptersTab(session: session)
        case .subtitles: SubtitleTab(session: session)
        case .audio: AudioTab(session: session)
        case .video: VideoTab(session: session)
        case .live: LiveTab(session: session)
        case .info: InfoTab(session: session)
        }
    }
}

// MARK: - Playlist

struct PlaylistTab: View {
    let session: FlayerSession
    @ObservedObject var playlist: PlaylistStore
    @StateObject private var query = FlayerLocal("")
    @StateObject private var anchor = FlayerLocal<Int?>(nil)

    /// Clearing a whole list cannot be undone, so it asks first.
    private func confirmClearPlaylist(_ visible: Set<UUID>) {
        let alert = NSAlert()
        alert.messageText = FL("清空播放列表？")
        alert.informativeText = FL("将移除全部 \(visible.count) 项，此操作无法撤销。媒体文件本身不会被删除。")
        alert.addButton(withTitle: FL("清空"))
        alert.addButton(withTitle: FL("取消"))
        alert.buttons.first?.hasDestructiveAction = true
        let clear = { [playlist] in
            if playlist.items.allSatisfy({ visible.contains($0.id) }) { playlist.removeAll() }
            else { playlist.remove(ids: visible) }
        }
        if let window = session.window {
            alert.beginSheetModal(for: window) { if $0 == .alertFirstButtonReturn { clear() } }
        } else if alert.runModal() == .alertFirstButtonReturn { clear() }
    }

    func visibleRows(matching text: String) -> [(offset: Int, element: MediaSource)] {
        let enabled = (session.attachedPreferences ?? FlayerPreferencesStore.shared).value.vodEnabled
        return playlist.items.enumerated().filter {
            QuickSearchView.showsURL($0.element.url, vodEnabled: enabled)
                && (text.isEmpty || $0.element.displayTitle.localizedCaseInsensitiveContains(text))
        }
    }

    var body: some View {
        let visible = visibleRows(matching: "")
        let filtered = query.value.isEmpty ? visible : visibleRows(matching: query.value)
        let selection = session.ui.playlistSelection.intersection(visible.lazy.map { $0.element.id })
        let style = session.ui.options.playlistStyle
        FlayerField(placeholder: FL("搜索播放列表"), text: $query.value, style: .search)
            .padding(.top, FlayerSpace.control)

        HStack(spacing: FlayerSpace.xxs) {
            FlayerIconButton(symbol: "plus", label: FL("添加文件"), size: FlayerMetrics.inspectorRowButton) { session.presentOpenPanel() }
            FlayerIconButton(symbol: "shuffle", label: FL("随机播放"), size: FlayerMetrics.inspectorRowButton, isOn: playlist.shuffleEnabled) {
                playlist.shuffleEnabled.toggle()
            }
            FlayerIconButton(symbol: repeatSymbol, label: FL("循环模式：\(repeatTitle)"), size: FlayerMetrics.inspectorRowButton, isOn: playlist.repeatMode != .none) {
                playlist.repeatMode = nextRepeat
            }
            FlayerIconButton(symbol: style == 0 ? "list.bullet" : "photo.on.rectangle", label: style == 0 ? FL("显示缩略图") : FL("显示默认列表"),
                             size: FlayerMetrics.inspectorRowButton, isOn: style != 0) {
                session.ui.options.playlistStyle = style == 0 ? 3 : 0
            }
            if PlayerInspectorGates(session: session).smartPlaylists {
                FlayerIconButton(symbol: "list.bullet.rectangle.portrait", label: FL("智能列表…"), size: FlayerMetrics.inspectorRowButton) {
                    guard PlayerInspectorGates(session: session).smartPlaylists else { return }
                    SmartPlaylistWindow.present(session: session)
                }
                .help(FL("智能列表…"))
                .inspectorEntryProbe(.smartPlaylists)
            }
            Spacer()
            if selection.isEmpty {
                Text(FL("\(visible.count) 项")).flayerFont(.caption).foregroundStyle(FlayerPalette.textSecondary)
            } else {
                FlayerPillButton(title: FL("已选 \(selection.count) 项 ✕"), style: .secondary, size: .compact) { session.ui.playlistSelection = [] }
                    .help(FL("取消选择"))
                    .accessibilityLabel(FL("取消选择（已选 \(selection.count) 项）"))
            }
            FlayerIconButton(symbol: "trash", label: selection.isEmpty ? FL("清空列表") : FL("移除选中项"), size: FlayerMetrics.inspectorRowButton,
                              isEnabled: !visible.isEmpty) {
                if selection.isEmpty { confirmClearPlaylist(Set(visible.map { $0.element.id })) }
                else { playlist.remove(ids: selection); session.ui.playlistSelection = [] }
            }
        }
        .padding(.vertical, FlayerSpace.gap)

        if visible.isEmpty {
            FlayerEmptyState(symbol: "list.bullet", title: FL("播放列表为空"), message: FL("拖入文件或文件夹即可添加"),
                             actionTitle: FL("添加文件")) { session.presentOpenPanel() }
        }
        ForEach(filtered, id: \.element.id) { index, item in
            Group {
                if style == 0 {
                    FlayerRow(title: item.displayTitle,
                              subtitle: rowSubtitle(item),
                              symbol: index == playlist.currentIndex ? "play.fill" : "film",
                              isPlaying: index == playlist.currentIndex) {
                        click(index, item)
                    }
                } else {
                    PlaylistThumbnailRow(item: item, lines: max(style, 2), wide: session.ui.options.playlistWideThumbnails,
                                         duration: playlist.duration(for: item),
                                         isCurrent: index == playlist.currentIndex) {
                        click(index, item)
                    }
                }
            }
            .background(RoundedRectangle(cornerRadius: FlayerRadius.control, style: .continuous)
                .fill(FlayerPalette.style(selection.contains(item.id), FlayerPalette.selectedFill, else: Color.clear)))
            .draggable(item.id.uuidString)
            .dropDestination(for: String.self) { values, _ in
                guard let raw = values.first, let id = UUID(uuidString: raw),
                      let from = playlist.items.firstIndex(where: { $0.id == id }), from != index else { return false }
                playlist.move(from: from, to: index > from ? index + 1 : index)
                return true
            }
            .contextMenu { contextMenu(index: index, item: item) }
        }
    }

    private func click(_ index: Int, _ item: MediaSource) {
        let flags = NSEvent.modifierFlags
        if flags.contains(.command) {
            if session.ui.playlistSelection.contains(item.id) { session.ui.playlistSelection.remove(item.id) } else { session.ui.playlistSelection.insert(item.id) }
            anchor.value = index
        } else if flags.contains(.shift) {
            let start = anchor.value ?? playlist.currentIndex
            let range = min(max(start, 0), index)...max(start, index)
            let rows = visibleRows(matching: "")
            session.ui.playlistSelection.formUnion(rows.compactMap { range.contains($0.offset) ? $0.element.id : nil })
        } else {
            session.ui.playlistSelection = []
            anchor.value = index
            playlist.play(at: index)
        }
    }

    @ViewBuilder
    private func contextMenu(index: Int, item: MediaSource) -> some View {
        let selection = session.ui.playlistSelection
        let targets = selection.contains(item.id)
            ? visibleRows(matching: "").compactMap { selection.contains($0.element.id) ? $0.element : nil } : [item]
        Button(FL("播放")) { playlist.play(at: index) }
        Button(FL("下一个播放")) {
            if let source = playlist.item(at: index) { _ = playlist.remove(at: index); playlist.insertNext(contentsOf: [source]) }
        }
        .disabled(index == playlist.currentIndex)
        Divider()
        Button(FL("在访达中显示")) { NSWorkspace.shared.activateFileViewerSelecting(targets.map(\.url).filter(\.isFileURL)) }
            .disabled(!targets.contains { $0.url.isFileURL })
        Button(FL("拷贝路径")) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(targets.map { $0.url.isFileURL ? $0.url.path : $0.url.absoluteString }.joined(separator: "\n"), forType: .string)
        }
        Button(FL("属性…")) { session.ui.overlay = .properties(item.url) }.disabled(!item.url.isFileURL)
        Divider()
        Button(targets.count > 1 ? FL("从列表移除 \(targets.count) 项") : FL("从列表移除")) {
            playlist.remove(ids: Set(targets.map(\.id)))
            session.ui.playlistSelection.subtract(targets.map(\.id))
        }
    }

    /// The duration when it is known, or the host of a network source; nothing otherwise (a local file's folder
    /// name says little, and the thumbnail rows carry the full path).
    private func rowSubtitle(_ item: MediaSource) -> String? {
        let duration = playlist.duration(for: item).flatMap { $0 > 0 ? FlayerFormat.time($0) : nil }
        let source = item.url.isFileURL ? nil : RemoteDriveRegistry.live.sourceLabel(for: item.url)
        let parts = [duration, source].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var repeatSymbol: String {
        switch playlist.repeatMode {
        case .one: return "repeat.1"
        default: return "repeat"
        }
    }

    private var repeatTitle: String {
        switch playlist.repeatMode {
        case .none: return FL("不循环")
        case .one: return FL("单个循环")
        default: return FL("列表循环")
        }
    }

    private var nextRepeat: RepeatMode {
        let all = RepeatMode.allCases
        let index = all.firstIndex(of: playlist.repeatMode) ?? 0
        return all[(index + 1) % all.count]
    }
}

/// Playlist row with a poster frame and N lines of details (缩略图 + N 行信息).
private struct PlaylistThumbnailRow: View {
    let item: MediaSource
    let lines: Int
    let wide: Bool
    let duration: Double?
    let isCurrent: Bool
    let action: () -> Void
    @StateObject private var poster = FlayerLocal<NSImage?>(nil)
    @StateObject private var fileFacts = FlayerLocal<(url: URL?, size: Int?, modified: Date?)>((nil, nil, nil))
    @StateObject private var hovering = FlayerLocal(false)

    var body: some View {
        let height = CGFloat(max(lines, 2)) * FlayerMetrics.inspectorThumbRowLineHeight + FlayerSpace.gap
        Button(action: action) {
            HStack(alignment: .top, spacing: FlayerSpace.control) {
                ZStack {
                    RoundedRectangle(cornerRadius: FlayerMetrics.inspectorThumbRadius, style: .continuous).fill(FlayerPalette.quietFill)
                    if let image = poster.value {
                        Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                    } else {
                        Image(systemName: item.url.isFileURL ? "film" : "globe").foregroundStyle(FlayerPalette.textTertiary)
                    }
                    if isCurrent {
                        Image(systemName: "play.fill").font(.flayerGlyph(FlayerMetrics.inspectorStatusGlyph, weight: .bold)).foregroundStyle(.white)
                            .padding(FlayerSpace.xs).background(Circle().fill(FlayerPalette.accent))
                    }
                }
                .frame(width: height * (wide ? 16 / 9 : 4 / 3), height: height)
                .clipShape(RoundedRectangle(cornerRadius: FlayerMetrics.inspectorThumbRadius, style: .continuous))
                VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                    Text(item.displayTitle).flayerFont(.rowLabel, emphasized: isCurrent)
                        .foregroundStyle(FlayerPalette.textPrimary)
                        .lineLimit(1).truncationMode(.middle)
                        .flayerFullText(item.displayTitle)
                    ForEach(Array(details.prefix(lines - 1).enumerated()), id: \.offset) { _, line in
                        Text(line).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textTertiary).lineLimit(1).truncationMode(.middle)
                            .flayerFullText(line)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(FlayerSpace.xs)
            .background(RoundedRectangle(cornerRadius: FlayerRadius.control, style: .continuous).fill(FlayerPalette.style(hovering.value, FlayerPalette.quietFill, else: Color.clear)))
            .contentShape(Rectangle())
        }
        .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(FlayerRadius.control))).focusEffectDisabled()
        .onHover { hovering.value = $0 }
        .task(id: item.url) {
            let url = item.url
            guard url.isFileURL else {
                fileFacts.value = (url, nil, nil)
                poster.value = nil
                return
            }
            if fileFacts.value.url != url {
                fileFacts.value = (url, nil, nil)
                poster.value = nil
            }
            let loadedFacts = await Task.detached(priority: .utility) { () -> (Int?, Date?) in
                let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                return (values?.fileSize, values?.contentModificationDate)
            }.value
            guard !Task.isCancelled else { return }
            fileFacts.value = (url, loadedFacts.0, loadedFacts.1)
            let at = duration.map { $0 > 0 ? min($0 * 0.1, 60) : 0 }
            let picture = await FlayerThumbnailCache.shared.image(for: url, at: at, width: 240)
            guard !Task.isCancelled else { return }
            poster.value = picture
        }
    }

    private var details: [String] {
        let url = item.url
        guard url.isFileURL else {
            let label = RemoteDriveRegistry.live.sourceLabel(for: url) ?? ""
            return RemoteDriveRegistry.live.owns(url) ? [label] : [label, url.absoluteString]
        }
        let cached: (url: URL?, size: Int?, modified: Date?) = fileFacts.value.url == url ? fileFacts.value : (url: nil, size: nil, modified: nil)
        return [
            duration.flatMap { $0 > 0 ? FL("时长 ") + FlayerFormat.time($0) : nil },
            cached.size.map { FlayerFileFacts.size(Int64($0)) + " · " + url.pathExtension.uppercased() },
            url.deletingLastPathComponent().lastPathComponent,
            cached.modified.map { FL("修改于 ") + FlayerFileFacts.date($0) },
            url.deletingLastPathComponent().path,
            url.lastPathComponent,
        ].compactMap { $0 }
    }
}

// MARK: - Chapters & bookmarks

enum ABLoopRules {
    static func availability(position: Double, loop: FlayerABLoop) -> (a: Bool, b: Bool, clear: Bool) {
        (a: loop.end.map { position < $0 } ?? true, b: loop.start.map { position > $0 } ?? true,
         clear: loop.start != nil || loop.end != nil)
    }

    /// The same commands as the keyboard and menu, including the runtime's saved-loop bookkeeping.
    enum Control {
        case a, b, clear

        func perform(using dispatch: (FlayerCommandID) -> Void) {
            switch self {
            case .a: dispatch(ABLoopCommands.markA)
            case .b: dispatch(ABLoopCommands.markB)
            case .clear: dispatch(ABLoopCommands.clear)
            }
        }
    }
}

struct ChaptersTab: View {
    @MainActor
    static func seekChapter(_ chapter: FlayerChapter, on session: FlayerSession) {
        session.controller.seek(.chapter(chapter.id))
    }

    @MainActor
    static func seekBookmark(_ mark: FlayerBookmark, on session: FlayerSession) {
        session.controller.seek(.absolute(mark.time))
    }

    let session: FlayerSession

    var body: some View {
        let model = session.model
        FlayerSectionHeader(title: FL("章节"))
        if model.chapters.isEmpty {
            Text(FL("当前媒体没有章节")).flayerFont(.caption).foregroundStyle(FlayerPalette.textSecondary).padding(.vertical, FlayerSpace.gap)
        }
        ForEach(model.chapters) { chapter in
            FlayerRow(title: chapter.title.isEmpty ? FL("章节 \(chapter.id + 1)") : chapter.title,
                      subtitle: FlayerFormat.time(chapter.start),
                      isSelected: model.currentChapterIndex == chapter.id, showsCheckmark: true) {
                Self.seekChapter(chapter, on: session)
            }
        }

        FlayerSectionHeader(title: FL("书签"), trailing: AnyView(
            FlayerPillButton(title: FL("添加"), symbol: "plus", style: .secondary, size: .compact) { session.controller.addBookmark(title: nil) }))
        if model.bookmarks.isEmpty {
            Text(FL("还没有书签")).flayerFont(.caption).foregroundStyle(FlayerPalette.textSecondary).padding(.vertical, FlayerSpace.gap)
        }
        ForEach(model.bookmarks) { mark in
            FlayerRow(title: mark.title, subtitle: FlayerFormat.time(mark.time), symbol: "bookmark.fill") {
                Self.seekBookmark(mark, on: session)
            } accessory: {
                Button { session.controller.removeBookmark(mark.id) } label: {
                    Image(systemName: "minus.circle").foregroundStyle(FlayerPalette.textTertiary)
                }.buttonStyle(FlayerPlainButtonStyle(focusShape: .circle)).focusEffectDisabled().help(FL("删除书签")).accessibilityLabel(FL("删除书签 \(mark.title)"))
            }
        }

        FlayerSectionHeader(title: FL("A-B 循环"))
        // A flow: the three pills sit in one row when they fit and wrap onto a second one when a longer value ("Nicht festgelegt")
        // would otherwise be cut (P5).
        let startTitle = "A  " + (model.abLoop.start.map(FlayerFormat.time) ?? FL("未设置"))
        let endTitle = "B  " + (model.abLoop.end.map(FlayerFormat.time) ?? FL("未设置"))
        let available = ABLoopRules.availability(position: model.position, loop: model.abLoop)
        let aReason = FL("A 点必须在 B 点之前")
        let bReason = FL("B 点必须在 A 点之后")
        InspectorChipFlow {
            FlayerPillButton(title: startTitle, style: .secondary, size: .compact, isEnabled: available.a) {
                ABLoopRules.Control.a.perform(using: session.perform)
            }
            .help(available.a ? startTitle : aReason)
            .accessibilityHint(available.a ? "" : aReason)
            FlayerPillButton(title: endTitle, style: .secondary, size: .compact, isEnabled: available.b) {
                ABLoopRules.Control.b.perform(using: session.perform)
            }
            .help(available.b ? endTitle : bReason)
            .accessibilityHint(available.b ? "" : bReason)
            FlayerPillButton(title: FL("清除"), style: .secondary, size: .compact, isEnabled: available.clear) {
                ABLoopRules.Control.clear.perform(using: session.perform)
            }
        }
        VodSkipPointsSectionLive(session: session).id("vod-skip-points")
    }
}

// MARK: - Subtitles

struct SeriesTrackForgetState: Equatable {
    let note: String?
    var enabled: Bool { note == nil }

    init(persistHistory: Bool, active: Bool) {
        if !persistHistory { note = FL("播放历史已关闭，不会记住音轨与字幕。") }
        else if !active { note = FL("当前播放的不是可识别的剧集。") }
        else { note = nil }
    }
}

extension FlayerSession {
    private static let seriesTrackFixture = FlayerSessionSlotKey<SeriesTrackForgetState>("player-inspector.seriesTracks")

    var snapshotSeriesTrackForget: SeriesTrackForgetState? {
        get { slots.value(for: Self.seriesTrackFixture) }
        set { slots.set(newValue, for: Self.seriesTrackFixture) }
    }
}

/// The same current-series action lives below the primary subtitle and external audio controls.
struct SeriesTrackForgetRowLive: View {
    let session: FlayerSession

    var body: some View {
        if PlayerInspectorGates(session: session).seriesTracks {
            let state = session.snapshotSeriesTrackForget ?? SeriesTrackForgetState(
                persistHistory: session.controller.configuration.persistHistory, active: session.controller.isSeriesTrackMemoryActive)
            let title = FL("忘记本剧的音轨与字幕选择")
            let forget = {
                guard session.snapshotSeriesTrackForget == nil else { return }
                session.forgetSeriesTrackChoices()
            }
            // Match the gap between subtitle chip rows (the row gap plus the chip group's padding).
            VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                Group {
                    if FlayerL10n.current.usesSourceText {
                        FlayerPillButton(title: title, symbol: "arrow.counterclockwise", style: .ghost, size: .compact,
                                         isEnabled: state.enabled, action: forget)
                    } else {
                        FlayerWrappingPillButton(title: title, symbol: "arrow.counterclockwise", style: .ghost, size: .compact,
                                                 isEnabled: state.enabled, maxLines: 2, action: forget)
                    }
                }
                .accessibilityLabel(title).accessibilityHint(state.note ?? "").help(state.note ?? title)
                .inspectorEntryProbe(.seriesTracks)
                if let note = state.note { InspectorStatusLine(text: note, prefixed: false) }
            }
        }
    }
}

struct SubtitleTab: View {
    static func turnOffPrimary(using dispatch: (FlayerCommandID) -> Void) {
        dispatch(SubtitleCommands.off)
    }

    let session: FlayerSession
    /// What a failed delete says, in a notice at the top of the list until it is dismissed.
    @StateObject private var notice: FlayerLocal<String?>
    /// A delete is asked about or going on: every remove button waits, so that two dialogs never stand for two rows.
    @StateObject private var deleting = FlayerLocal(false)

    init(session: FlayerSession) {
        self.session = session
        _notice = StateObject(wrappedValue: FlayerLocal(session.ui.snapshotSubtitleNotice))
    }

    /// The AI result behind an external track (nil for every other subtitle); a snapshot supplies its own.
    private func aiResult(_ track: FlayerTrack) -> AISubtitleTrackResult? {
        guard track.isExternal else { return nil }
        if let injected = session.ui.snapshotAIResults { return injected[track.id] }
        return session.controller.aiSubtitleResult(for: track.id)
    }

    /// One track of a list: an AI result by its readable name with the remove button, anything else as it was.
    @ViewBuilder private func trackRow(_ track: FlayerTrack, isSelected: Bool, select: @escaping () -> Void) -> some View {
        let result = aiResult(track)
        let row = SubtitleRowPresentation(track: track, result: result)
        if let result, row.isRemovable || row.isFromCache {
            FlayerRow(title: row.title, subtitle: row.subtitle, symbol: row.symbol, isSelected: isSelected, showsCheckmark: true, action: select) {
                HStack(spacing: FlayerSpace.xs) {
                    if row.isFromCache { FlayerBadge(text: FL("来自缓存")) }
                    if row.isRemovable {
                        Button { requestDelete(track, result) } label: {
                            Image(systemName: "xmark.circle").foregroundStyle(FlayerPalette.textTertiary)
                        }
                        .buttonStyle(FlayerPlainButtonStyle(focusShape: .circle)).focusEffectDisabled()
                        .disabled(deleting.value)
                        .help(FL("删除这条字幕")).accessibilityLabel(FL("删除这条字幕")).accessibilityHint(row.title)
                    }
                }
            }
            .help(row.help ?? "")
            // The delete is also an action of the row, so that VoiceOver reaches it even when the button inside the row is merged into it.
            .accessibilityAction(named: FL("删除这条字幕")) { if row.isRemovable, !deleting.value { requestDelete(track, result) } }
        } else {
            FlayerRow(title: row.title, symbol: row.symbol, isSelected: isSelected, showsCheckmark: true, action: select)
                .help(row.help ?? "")
        }
    }

    /// Deleting removes a file for good: ask first (the coordinator restores the previous primary subtitle by itself).
    private func requestDelete(_ track: FlayerTrack, _ result: AISubtitleTrackResult) {
        guard !deleting.value else { return }
        let session = session, name = result.displayName
        // What was clicked, as it is now: the same track must still be this file and this record after the person has answered.
        let file = session.controller.aiSubtitleFile(for: track.id), recordID = result.record.id
        let flow = AISubtitleDeletionFlow(
            offersTranslations: { await session.controller.translationsExist(forAIResult: track.id) },
            confirm: { offers in
                await FlayerDialog.run(window: session.window) { finish in
                    FlayerDeleteAISubtitleDialog(name: name, offersTranslations: offers, finish: finish)
                }
            },
            delete: { withTranslations in
                try await session.controller.deleteAISubtitleResult(track.id, includingTranslations: withTranslations)
            },
            stillCurrent: {
                session.model.tracks.contains { $0.id == track.id }
                    && session.controller.aiSubtitleFile(for: track.id) == file
                    && session.controller.aiSubtitleResult(for: track.id)?.record.id == recordID
            })
        deleting.value = true
        Task { @MainActor in
            defer { deleting.value = false }
            if case .failed(let reason) = await flow.run() { notice.value = reason }
        }
    }

    var body: some View {
        let model = session.model
        let tracks = model.tracks.filter { $0.id.kind == .subtitle }
        FlayerSectionHeader(title: FL("主字幕"))
        if let text = notice.value {
            FlayerInlineNotice(text: text, actions: [FlayerNoticeAction(title: FL("好")) { notice.value = nil }], status: .error, compact: true)
        }
        FlayerRow(title: FL("关闭"), symbol: "nosign", isSelected: model.selectedTracks[.subtitle] == nil, showsCheckmark: true) {
            Self.turnOffPrimary(using: session.perform)
        }
        ForEach(tracks) { track in
            trackRow(track, isSelected: model.selectedTracks[.subtitle] == track.id) {
                session.controller.select(track: track.id, kind: .subtitle)
            }
        }
        // Two groups of chips on two rows (the Simplified Chinese layout); when a language needs more than that, all five chips flow
        // together while that pairs them up (P5, D12), else they are equal-width chips whose titles may take two lines (F3).
        // 翻译字幕, AI 识别 and 浏览 follow the back end's availability of the current item; a disabled chip says why (tooltip, hint).
        let availability = session.controller.subtitleActionAvailability
        InspectorChipGroups(first: [
            InspectorChip(title: FL("加载字幕"), symbol: "plus") { session.loadExternal(kind: .subtitle) },
            InspectorChip(title: FL("翻译字幕"), symbol: "character.bubble", style: .prominent, isEnabled: availability.translate.isEnabled,
                          disabledReason: availability.translate.reason) { session.ui.overlay = .translate },
        ], second: [
            InspectorChip(title: FL("在线字幕"), symbol: "magnifyingglass") { FlayerOnlineSubtitlePanel.show(session: session) },
            InspectorChip(title: FL("AI 识别"), symbol: "waveform.badge.mic", isEnabled: availability.recognize.isEnabled,
                          disabledReason: availability.recognize.reason) { FlayerTranscriptionPanel.show(session: session) },
            InspectorChip(title: FL("浏览"), symbol: "text.quote", isEnabled: availability.browse.isEnabled,
                          disabledReason: availability.browse.reason) { session.ui.overlay = .subtitleBrowser },
        ])
        SeriesTrackForgetRowLive(session: session)

        if model.capabilities.supportsSecondarySubtitle {
            FlayerSectionHeader(title: FL("次字幕（双语）"))
            FlayerRow(title: FL("关闭"), symbol: "nosign", isSelected: model.secondarySubtitle == nil, showsCheckmark: true) {
                session.controller.selectSecondarySubtitle(nil)
            }
            ForEach(tracks.filter { $0.id != model.selectedTracks[.subtitle] }) { track in
                trackRow(track, isSelected: model.secondarySubtitle == track.id) {
                    session.controller.selectSecondarySubtitle(track.id)
                }
            }
        }

        FlayerSectionHeader(title: FL("同步"))
        DelayStepper(title: FL("字幕延迟"), value: model.subtitleDelay) { session.controller.setSubtitleDelay($0) }
        if PlayerInspectorGates(session: session).subtitleSync {
            let local = session.model.media?.sourceURL?.isFileURL == true
            let title = FL("语音对齐字幕…")
            let reason = FL("只能用于本机文件。")
            InspectorChipFlow {
                FlayerPillButton(title: title, symbol: "waveform", style: .secondary, size: .compact, isEnabled: local) {
                    guard PlayerInspectorGates(session: session).subtitleSync,
                          session.model.media?.sourceURL?.isFileURL == true else { return }
                    LocalSubtitleSyncPanel.present(session: session)
                }
                .help(local ? title : reason).accessibilityHint(local ? "" : reason)
                .inspectorEntryProbe(.subtitleSync)
            }
        }

        if model.live == nil {
            FlayerSectionHeader(title: FL("弹幕"))
            if let vod = session.ui.vodDanmaku {
                @Bindable var ui = session.ui
                FlayerToggleRow(title: FL("显示弹幕 · \(vod.items.count) 条"), isOn: $ui.danmakuEnabled)
                FlayerSliderRow(title: FL("不透明度"), value: $ui.danmakuOpacity, range: 0.2...1, defaultValue: 0.85, format: { FlayerL10n.percent($0) })
                FlayerSliderRow(title: FL("字号"), value: $ui.danmakuFontScale, range: 0.6...1.6, defaultValue: 1, format: { FlayerL10n.percent($0) })
                FlayerSliderRow(title: FL("密度"), value: $ui.danmakuDensity, range: 0.2...1, defaultValue: 1, format: { FlayerL10n.percent($0) })
            }
            let matchTitle = session.ui.vodDanmaku == nil ? FL("弹弹play 匹配…") : FL("更换弹幕…")
            InspectorChipFlow {
                FlayerPillButton(title: matchTitle, symbol: "text.bubble", style: .secondary, size: .compact,
                                 isEnabled: session.model.media?.sourceURL?.isFileURL == true) {
                    FlayerDandanplayPanel.show(session: session)
                }
                .help(matchTitle)
                FlayerPillButton(title: FL("本地弹幕文件…"), symbol: "doc.text", style: .secondary, size: .compact, isEnabled: session.model.media != nil) {
                    session.presentDanmakuFilePanel()
                }
                .help(FL("本地弹幕文件…"))
            }
            .padding(.vertical, FlayerSpace.xs)
        }

        FlayerSectionHeader(title: FL("样式"))
        SubtitleStyleEditor(session: session)
    }
}

struct DelayStepper: View {
    let title: String
    let value: Double
    /// The size of one press; the default is the tenth of a second of the file delays.
    var step = 0.1
    /// The localized format of the value (`FlayerL10n.decimal`).
    var format = FL("%+.1f 秒")
    let set: (Double) -> Void

    private var isDefaultStep: Bool { abs(step - 0.1) < 1e-9 }

    /// The next value in a direction. Finer steps are snapped to the step so that repeated presses do not drift (0.12 + 0.01 stays 0.13).
    func moved(_ direction: Double) -> Double {
        let next = value + direction * step
        return isDefaultStep ? next : (next / step).rounded() * step
    }

    private var stepText: String { isDefaultStep ? "" : FlayerL10n.decimal("%.2f", step) }

    var body: some View {
        HStack(spacing: FlayerSpace.gap) {
            Text(title).flayerFont(.callout).foregroundStyle(FlayerPalette.textSecondary)
            Spacer()
            FlayerIconButton(symbol: "minus", label: isDefaultStep ? FL("-0.1 秒") : FL("-\(stepText) 秒"), size: FlayerMetrics.inspectorHeaderButton) { set(moved(-1)) }
            Text(FlayerL10n.decimal(format, value))
                .flayerFont(.time)
                .foregroundStyle(FlayerPalette.style(abs(value) > 0.001, FlayerPalette.accent, else: FlayerPalette.textPrimary))
                .frame(minWidth: 64)
                .contentTransition(.numericText(value: value))
            FlayerIconButton(symbol: "plus", label: isDefaultStep ? FL("+0.1 秒") : FL("+\(stepText) 秒"), size: FlayerMetrics.inspectorHeaderButton) { set(moved(1)) }
            FlayerIconButton(symbol: "arrow.counterclockwise", label: FL("重置"), size: FlayerMetrics.inspectorHeaderButton, isEnabled: abs(value) > 0.001) { set(0) }
        }
        .padding(.vertical, FlayerSpace.xxs)
    }
}

struct SubtitleStyleEditor: View {
    let session: FlayerSession

    var body: some View {
        let model = session.model
        let style = model.subtitleStyle
        // Only the mpv engine applies a style override; AVPlayerLayer draws its legible tracks itself.
        let supported = model.capabilities.supportsSubtitleStyleOverride
        if !supported {
            Text(FL("当前内核不支持覆盖字幕样式")).flayerFont(.caption).foregroundStyle(FlayerPalette.textSecondary)
        }
        Group {
            FlayerSliderRow(title: FL("字号"), value: binding(\.fontSize, style), range: 20...96, step: 1, defaultValue: 46)
            FlayerSliderRow(title: FL("描边"), value: binding(\.outlineWidth, style), range: 0...8, step: 0.5, defaultValue: 2.5,
                            format: { FlayerL10n.decimal("%.1f", $0) }) { _ in }
            FlayerSliderRow(title: FL("阴影"), value: binding(\.shadowOffset, style), range: 0...6, step: 0.5, defaultValue: 1,
                            format: { FlayerL10n.decimal("%.1f", $0) }) { _ in }
            FlayerSliderRow(title: FL("底部边距"), value: binding(\.bottomMarginPercent, style), range: 0...30, step: 1, defaultValue: 6,
                            format: { FlayerL10n.percent($0 / 100) }) { _ in }
            FlayerToggleRow(title: FL("覆盖 ASS 样式"), subtitle: FL("用上面的样式替换特效字幕的原有样式"),
                            isOn: Binding(get: { style.overrideASS },
                                          set: { var s = style; s.overrideASS = $0; session.controller.setSubtitleStyle(s) }))
        }
        .disabled(!supported)
        .opacity(supported ? 1 : 0.5)
    }

    private func binding(_ path: WritableKeyPath<FlayerSubtitleStyle, Double>, _ style: FlayerSubtitleStyle) -> Binding<Double> {
        Binding(get: { style[keyPath: path] },
                set: { var s = session.model.subtitleStyle; s[keyPath: path] = $0; session.controller.setSubtitleStyle(s) })
    }
}

// MARK: - Audio

struct AudioTab: View {
    let session: FlayerSession
    private let bands10 = ["31", "62", "125", "250", "500", "1k", "2k", "4k", "8k", "16k"]

    var body: some View {
        @Bindable var ui = session.ui
        let model = session.model
        let source = AudioEffectInspectorSources.source(for: session)
        let _ = source?.changes.count
        let state = source?.inspectorState ?? .idle
        let rows = AudioEffectInspectorRows(state)
        FlayerSectionHeader(title: FL("音轨"))
        ForEach(model.tracks.filter { $0.id.kind == .audio }) { track in
            FlayerRow(title: trackTitle(track), symbol: "waveform", isSelected: model.selectedTracks[.audio] == track.id, showsCheckmark: true) {
                session.controller.select(track: track.id, kind: .audio)
            }
        }
        FlayerPillButton(title: FL("加载外部音轨"), symbol: "plus", style: .secondary, size: .compact) { session.loadExternal(kind: .audio) }
            .padding(.vertical, FlayerSpace.gap)

        SeriesTrackForgetRowLive(session: session)

        FlayerSectionHeader(title: FL("音效"))
        AudioEffectInspectorSection(source: source, openAudioSettings: { session.onShowSettings?(.audio) })

        FlayerSectionHeader(title: FL("音量与同步"))
        FlayerSliderRow(title: FL("音量"), value: Binding(get: { model.volume * 100 }, set: { session.controller.setVolume($0 / 100) }),
                        range: 0...200, step: 1, defaultValue: 100, format: { FlayerL10n.percent($0 / 100) })
        DelayStepper(title: FL("音频延迟"), value: model.audioDelay) { session.controller.setAudioDelay($0) }
        FlayerToggleRow(title: FL("变速时保持音高"), isOn: Binding(get: { ui.audio.preservePitch },
                                                         set: { ui.audio.preservePitch = $0; session.commitAudio() }))
            .disabled(!model.capabilities.supportsAudioFilters && model.media != nil)

        // The user's own equalizer is independent of the modes: last in the tab, and the one control that also works on the system engine.
        let engineAllows = model.capabilities.supportsAudioFilters || model.media == nil || state.availability == .avfoundation
        Group {
            FlayerSectionHeader(title: FL("均衡器"))
            FlayerToggleRow(title: FL("启用均衡器"), subtitle: FL("你自己调的频段，任何模式下都生效"),
                            isOn: Binding(get: { ui.audio.equalizerEnabled }, set: { ui.audio.equalizerEnabled = $0; session.commitAudio() }))
            if ui.audio.equalizerEnabled {
                HStack(alignment: .bottom, spacing: FlayerSpace.xs) {
                    ForEach(Array(ui.audio.equalizerGains.enumerated()), id: \.offset) { index, gain in
                        VStack(spacing: FlayerSpace.xs) {
                            Text(FlayerL10n.decimal("%+.0f", gain)).flayerFont(size: FlayerMetrics.minimumTextSize, weight: .medium, monospacedDigits: true)
                                .foregroundStyle(FlayerPalette.textTertiary)
                            VerticalGainSlider(value: Binding(get: { ui.audio.equalizerGains[index] },
                                                              set: { ui.audio.equalizerGains[index] = $0 }),
                                               onCommit: { session.commitAudio() },
                                               band: index < bands10.count && ui.audio.equalizerGains.count == 10 ? bands10[index] : FL("第 \(index + 1) 段"))
                                .frame(height: FlayerMetrics.inspectorGainSliderHeight)
                            Text(index < bands10.count && ui.audio.equalizerGains.count == 10 ? bands10[index] : "\(index + 1)")
                                .flayerFont(size: FlayerMetrics.minimumTextSize).foregroundStyle(FlayerPalette.textTertiary)
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
                HStack {
                    FlayerPillButton(title: FL("重置"), style: .secondary, size: .compact) {
                        ui.audio.equalizerGains = Array(repeating: 0, count: ui.audio.equalizerGains.count); session.commitAudio()
                    }
                    Spacer()
                }
            }
        }
        .disabled(!rows.equalizerEnabled || !engineAllows)
    }
}

struct VerticalGainSlider: View {
    @Binding var value: Double
    var range: ClosedRange<Double> = -12...12
    let onCommit: () -> Void
    var band = ""

    var body: some View {
        GeometryReader { proxy in
            let height = proxy.size.height
            let fraction = (value - range.lowerBound) / (range.upperBound - range.lowerBound)
            ZStack(alignment: .bottom) {
                Capsule().fill(FlayerPalette.trackBackground).frame(width: FlayerMetrics.equalizerTrack)
                Rectangle().fill(FlayerPalette.textTertiary).frame(width: FlayerSpace.control, height: FlayerMetrics.outlineWidth).offset(y: -height / 2)
                Capsule().fill(FlayerPalette.played).frame(width: FlayerMetrics.equalizerTrack, height: max(FlayerMetrics.equalizerTrack, height * fraction))
                Circle().fill(FlayerPalette.OnVideo.played).frame(width: FlayerMetrics.equalizerThumb, height: FlayerMetrics.equalizerThumb)
                    .flayerShadow(.thumb)
                    .offset(y: -height * fraction + FlayerMetrics.equalizerThumb / 2)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { g in
                    let f = 1 - min(max(Double(g.location.y / height), 0), 1)
                    value = ((range.lowerBound + f * (range.upperBound - range.lowerBound)) * 2).rounded() / 2
                }
                .onEnded { _ in onCommit() })
        }
        .flayerKeyAdjustable(shape: .rounded(FlayerRadius.control)) { press in
            let up = press.key == .upArrow || press.key == .rightArrow
            value = min(max(value + (up ? 0.5 : -0.5), range.lowerBound), range.upperBound)
            onCommit()
            return true
        }
        .accessibilityElement()
        .accessibilityLabel(Text(FL("均衡器 \(band)")))
        .accessibilityValue(Text(FlayerL10n.decimal(FL("%+.1f 分贝"), value)))
        .accessibilityAdjustableAction { direction in
            value = min(max(value + (direction == .increment ? 0.5 : -0.5), range.lowerBound), range.upperBound)
            onCommit()
        }
    }
}

// MARK: - Video

struct VideoTab: View {
    let session: FlayerSession

    var body: some View {
        @Bindable var ui = session.ui
        let model = session.model
        let quality = session.controller.webQuality
        if quality.isAvailable {
            FlayerSectionHeader(title: FL("清晰度"))
            FlayerRow(title: FL("自动（最高）"), subtitle: quality.choice == .automatic ? quality.playingLabel : nil,
                      isSelected: quality.choice == .automatic, showsCheckmark: true) { session.selectWebQuality(nil) }
            ForEach(quality.entries) { entry in
                FlayerRow(title: entry.label,
                          subtitle: [entry.codec?.uppercased(), FlayerFormat.bitrate(entry.bitrate), entry.isHDR ? "HDR" : nil,
                                     entry.id == quality.playingEntryID ? FL("正在播放") : nil].compactMap { $0 }.joined(separator: " · "),
                          isSelected: quality.choice != .automatic && entry.id == quality.selectedEntryID, showsCheckmark: true) { session.selectWebQuality(entry.id) }
            }
        }
        FlayerSectionHeader(title: FL("播放内核"))
        FlayerFittingSegmented(label: FL("播放内核"), selection: Binding(get: { model.engine }, set: { engine in
            Task { do { try await session.controller.switchEngine(engine) }
                   catch is CancellationError {}
                   catch let error as FlayerError where error.category == .cancelled {}
                   catch { session.ui.showOSD(FL("切换内核失败：\(error.localizedDescription)"), symbol: "exclamationmark.triangle") } }
        }), items: [FlayerSegmentItem(value: FlayerEngineKind.mpv, title: FL("mpv（推荐）")),
                    FlayerSegmentItem(value: FlayerEngineKind.avfoundation, title: FL("系统 AVFoundation"))])

        FlayerSectionHeader(title: FL("画面调节"), trailing: AnyView(
            FlayerPillButton(title: FL("全部重置"), style: .ghost, size: .compact) { ui.video = FlayerVideoAdjustments(); session.commitVideo() }))
        Group {
            adjust(FL("亮度"), \.brightness, -100...100)
            adjust(FL("对比度"), \.contrast, -100...100)
            adjust(FL("饱和度"), \.saturation, -100...100)
            adjust(FL("色调"), \.hue, -100...100)
            adjust(FL("伽马"), \.gamma, -100...100)
            adjust(FL("锐化"), \.sharpen, 0...100)
            adjust(FL("降噪"), \.denoise, 0...100)
        }
        .disabled(!model.capabilities.supportsVideoFilters && model.media != nil)
        FlayerToggleRow(title: FL("去色带"), isOn: Binding(get: { ui.video.deband }, set: { ui.video.deband = $0; session.commitVideo() }))
        FlayerToggleRow(title: FL("反交错"), isOn: Binding(get: { ui.video.deinterlace }, set: { ui.video.deinterlace = $0; session.commitVideo() }))

        FlayerSectionHeader(title: FL("几何"))
        // The four buttons and the aspect menu share a row when they fit; otherwise the menu moves to its own line (P6).
        let transforms = HStack(spacing: FlayerSpace.xxs) {
            FlayerIconButton(symbol: "rotate.left", label: FL("向左旋转")) {
                ui.video.rotationDegrees = (ui.video.rotationDegrees + 270) % 360; session.commitVideo()
            }
            FlayerIconButton(symbol: "rotate.right", label: FL("向右旋转")) {
                ui.video.rotationDegrees = (ui.video.rotationDegrees + 90) % 360; session.commitVideo()
            }
            FlayerIconButton(symbol: "arrow.left.and.right.righttriangle.left.righttriangle.right", label: FL("水平翻转"),
                             isOn: ui.video.flipHorizontal) { ui.video.flipHorizontal.toggle(); session.commitVideo() }
            FlayerIconButton(symbol: "arrow.up.and.down.righttriangle.up.righttriangle.down", label: FL("垂直翻转"),
                             isOn: ui.video.flipVertical) { ui.video.flipVertical.toggle(); session.commitVideo() }
        }
        let aspectTitle = FL("比例：") + aspectLabel(ui.video.aspectRatio)
        ViewThatFits(in: .horizontal) {
            HStack(spacing: FlayerSpace.md) { transforms; Spacer(minLength: 0); aspectMenu(aspectTitle, fills: false) }
            // Below the buttons it is the same plate at the full width, and its own title carries the label (D4).
            VStack(alignment: .leading, spacing: FlayerSpace.xs) { transforms; aspectMenu(aspectTitle, fills: true) }
                .padding(.bottom, FlayerSpace.xs)
        }
        FlayerSliderRow(title: FL("缩放"), value: Binding(get: { ui.video.zoom * 100 }, set: { ui.video.zoom = $0 / 100 }),
                        range: 50...300, step: 5, defaultValue: 100, format: { FlayerL10n.percent($0 / 100) }) { _ in session.commitVideo() }

        FlayerSectionHeader(title: FL("着色器"))
        PictureEffectInspectorSection(session: session, store: session.attachedPreferences ?? .shared)
    }

    private func aspectMenu(_ title: String, fills: Bool) -> some View {
        @Bindable var ui = session.ui
        return InspectorMenu(title: title, fills: fills) {
            ForEach(aspectOptions, id: \.0) { option in
                Button(option.0) { ui.video.aspectRatio = option.1; session.commitVideo() }
            }
        }
    }

    private var aspectOptions: [(String, Double?)] {
        [(FL("原始"), nil), ("16:9", 16.0 / 9), ("4:3", 4.0 / 3), ("21:9", 21.0 / 9), ("2.35:1", 2.35), ("1:1", 1)]
    }

    private func aspectLabel(_ value: Double?) -> String {
        guard let value else { return FL("原始") }
        return aspectOptions.first { $0.1.map { abs($0 - value) < 0.01 } ?? false }?.0 ?? FlayerL10n.decimal("%.2f", value)
    }

    private func adjust(_ title: String, _ path: WritableKeyPath<FlayerVideoAdjustments, Double>, _ range: ClosedRange<Double>) -> some View {
        FlayerSliderRow(title: title,
                        value: Binding(get: { session.ui.video[keyPath: path] }, set: { session.ui.video[keyPath: path] = $0 }),
                        range: range, step: 1, defaultValue: 0, onCommit: { _ in session.commitVideo() })
    }
}

// MARK: - Live

struct LiveTab: View {
    let session: FlayerSession

    var body: some View {
        @Bindable var ui = session.ui
        if let live = session.model.live {
            HStack(spacing: FlayerSpace.control) {
                Circle().fill(Color(hex: live.platform.brandColorHex)).frame(width: FlayerMetrics.iconButton + FlayerSpace.xxs, height: FlayerMetrics.iconButton + FlayerSpace.xxs)
                    .overlay(Text(String(live.platform.displayName.prefix(1))).flayerFont(.headline).foregroundStyle(.white))
                VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                    Text(live.roomTitle).flayerFont(.headline).foregroundStyle(FlayerPalette.textPrimary).lineLimit(2)
                    Text([live.streamer, live.platform.displayName, FL("房间 \(live.roomID)")].compactMap { $0 }.joined(separator: " · "))
                        .flayerFont(.caption).foregroundStyle(FlayerPalette.textSecondary)
                }
            }
            .padding(.vertical, FlayerSpace.control)

            FlayerSectionHeader(title: FL("画质"))
            ForEach(live.variants) { variant in
                FlayerRow(title: FlayerL10n.displayWords(variant.label),
                          subtitle: [variant.height.map { "\($0)p" }, variant.framesPerSecond.map { FlayerL10n.decimal("%.0ffps", $0) },
                                     FlayerFormat.bitrate(variant.bitrate), variant.codec?.uppercased(),
                                     variant.requiresLogin ? FL("需登录") : nil].compactMap { $0 }.joined(separator: " · "),
                          isSelected: variant.id == live.selectedVariantID, showsCheckmark: true) {
                    Task { do { try await session.controller.selectLiveVariant(variant.id) }
                           catch { session.ui.showOSD(error.localizedDescription, symbol: "exclamationmark.triangle") } }
                }
            }
            if !live.lines.isEmpty {
                FlayerSectionHeader(title: FL("线路"))
                ForEach(live.lines) { line in
                    FlayerRow(title: FlayerL10n.displayWords(line.label), symbol: "network", isSelected: line.id == live.selectedLineID, showsCheckmark: true) {
                        Task { do { try await session.controller.selectLiveLine(line.id) }
                               catch { session.ui.showOSD(error.localizedDescription, symbol: "exclamationmark.triangle") } }
                    }
                }
            }
            FlayerSectionHeader(title: FL("弹幕"))
            if live.danmakuAvailable {
                FlayerToggleRow(title: FL("显示弹幕"), isOn: $ui.danmakuEnabled)
                FlayerSliderRow(title: FL("不透明度"), value: $ui.danmakuOpacity, range: 0.2...1, defaultValue: 0.85,
                                format: { FlayerL10n.percent($0) })
                FlayerSliderRow(title: FL("速度"), value: $ui.danmakuSpeed, range: 0.5...2, defaultValue: 1,
                                format: { FlayerL10n.decimal("%.1f×", $0) })
                FlayerSliderRow(title: FL("显示区域"), value: $ui.danmakuArea, range: 0.25...1, defaultValue: 0.5,
                                format: { FlayerL10n.percent($0) })
            } else {
                Text(FL("这个直播间暂不支持弹幕")).flayerFont(.caption).foregroundStyle(FlayerPalette.textSecondary)
            }
        } else {
            FlayerEmptyState(symbol: "dot.radiowaves.left.and.right", title: FL("当前不是直播"),
                             actionTitle: FL("打开直播网页")) { session.presentLive() }
        }
    }
}

// MARK: - Info

struct InfoTab: View {
    let session: FlayerSession
    @Environment(\.flayerTextScale) private var textScale

    /// Every label the tab can show, so the label column is the same in each section and does not move when a row appears.
    private var labels: [String] {
        [FL("标题"), FL("来源"), FL("容器"), FL("时长"), FL("编码"), FL("分辨率"), FL("帧率"), FL("位深"), "HDR", FL("硬件解码"), FL("渲染"),
         FL("声道"), FL("采样率"), FL("掉帧"), FL("显示帧率"), FL("音画同步"), FL("视频码率"), FL("音频码率"), FL("缓存")]
    }

    /// One label column for the whole tab (G1): as wide as the widest label up to half the row, never cutting a word.
    private var labelColumn: CGFloat {
        InspectorFit.labelColumn(labels: labels, style: .callout, scale: textScale,
                                 containerWidth: InspectorFit.contentWidth(textScale: textScale), minimum: FlayerMetrics.inspectorInfoLabelWidth)
    }

    /// The gap between the label column and the values. Where the column is as wide as the widest label (every language but
    /// Simplified Chinese, whose labels are narrower than its fixed column), the widest label would end `sm` plus the measuring
    /// slack from its value, which reads as touching in a dense tab (D18): there the gap is `md`.
    private var columnGap: CGFloat { labelColumn > FlayerMetrics.inspectorInfoLabelWidth ? FlayerSpace.md : FlayerSpace.sm }

    var body: some View {
        let model = session.model
        if let media = model.media {
            FlayerSectionHeader(title: FL("媒体"))
            info(FL("标题"), media.title)
            info(FL("来源"), media.sourceURL.map { $0.isFileURL ? $0.path : (RemoteDriveRegistry.live.sourceLabel(for: $0) ?? FL("网络")) })
            info(FL("容器"), media.container)
            info(FL("时长"), model.duration.map(FlayerFormat.time))
            let video = Self.videoRows(media), audio = Self.audioRows(media)
            if !video.isEmpty {
                FlayerSectionHeader(title: FL("视频"))
                ForEach(video, id: \.label) { info($0.label, $0.value) }
            }
            if !audio.isEmpty {
                FlayerSectionHeader(title: FL("音频"))
                ForEach(audio, id: \.label) { info($0.label, $0.value) }
            }
            if let stats = model.stats {
                FlayerSectionHeader(title: FL("实时统计"))
                info(FL("掉帧"), FL("\(stats.droppedFrames)（解码 \(stats.decoderDroppedFrames)）"))
                info(FL("显示帧率"), stats.displayFPS.map { FlayerL10n.decimal("%.2f", $0) })
                info(FL("音画同步"), stats.avSyncSeconds.map { FlayerL10n.decimal(FL("%+.3f 秒"), $0) })
                info(FL("视频码率"), FlayerFormat.bitrate(stats.videoBitrate))
                info(FL("音频码率"), FlayerFormat.bitrate(stats.audioBitrate))
                info(FL("缓存"), stats.cacheSeconds.map { FlayerL10n.decimal(FL("%.1f 秒"), $0) })
            }
            HStack {
                FlayerPillButton(title: FL("复制信息"), symbol: "doc.on.doc", style: .secondary, size: .compact) { copyReport(media, model) }
                Spacer()
            }
            .padding(.top, FlayerSpace.control)
        } else {
            FlayerEmptyState(symbol: "info.circle", title: FL("没有正在播放的媒体"))
        }
    }

    /// The rows of the 视频 section that have a value; empty (so no heading) for an audio-only file.
    static func videoRows(_ media: FlayerMediaInfo) -> [(label: String, value: String)] {
        let rows: [(String, String?)] = [
            (FL("编码"), [media.videoCodec, media.videoProfile].compactMap { $0 }.joined(separator: " ")),
            (FL("分辨率"), media.width.flatMap { w in media.height.map { "\(w) × \($0)" } }),
            (FL("帧率"), media.framesPerSecond.map { FlayerL10n.decimal("%.3f fps", $0) }),
            (FL("位深"), media.bitDepth.map { "\($0) bit" }),
            ("HDR", media.hdr == .sdr ? "SDR" : media.hdr.rawValue.uppercased()),
            (FL("硬件解码"), media.hardwareDecoding ? FL("已启用") : FL("未启用")),
            (FL("渲染"), media.renderer),
        ]
        // Without a video track only the always-present flags (HDR, hardware decoding, renderer) remain: they say nothing.
        let hasVideo = !media.isAudioOnly && (media.videoCodec?.isEmpty == false || media.width != nil || media.height != nil || media.framesPerSecond != nil)
        return hasVideo ? present(rows) : []
    }

    /// The rows of the 音频 section that have a value; empty (so no heading) for a file without an audio track.
    static func audioRows(_ media: FlayerMediaInfo) -> [(label: String, value: String)] {
        present([(FL("编码"), media.audioCodec), (FL("声道"), media.audioChannels.map { "\($0)" }),
                 (FL("采样率"), media.audioSampleRate.map { "\($0) Hz" })])
    }

    private static func present(_ rows: [(String, String?)]) -> [(label: String, value: String)] {
        rows.compactMap { row in row.1.flatMap { $0.isEmpty ? nil : (label: row.0, value: $0) } }
    }

    @ViewBuilder
    private func info(_ label: String, _ value: String?) -> some View {
        if let value, !value.isEmpty {
            HStack(alignment: .top, spacing: columnGap) {
                Text(label).flayerFont(.callout).foregroundStyle(FlayerPalette.textSecondary)
                    .frame(width: labelColumn, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                Text(value).flayerFont(.callout).foregroundStyle(FlayerPalette.textPrimary).textSelection(.enabled)
                    .lineLimit(3).truncationMode(.middle)
                    .flayerFullText(value)
                Spacer(minLength: 0)
            }
            .padding(.vertical, FlayerSpace.xxs)
        }
    }

    private func copyReport(_ media: FlayerMediaInfo, _ model: FlayerPlayerModel) {
        let lines = [
            FL("标题: \(media.title)"), FL("容器: \(media.container ?? "-")"),
            Self.videoRows(media).isEmpty ? nil : FL("视频: \(media.videoCodec ?? "-") \(media.width ?? 0)x\(media.height ?? 0) \(media.framesPerSecond ?? 0)fps \(media.bitDepth ?? 8)bit \(media.hdr.rawValue)"),
            Self.audioRows(media).isEmpty ? nil : FL("音频: \(media.audioCodec ?? "-") \(media.audioChannels ?? 0)ch \(media.audioSampleRate ?? 0)Hz"),
            FL("内核: \(media.engine.rawValue)  渲染: \(media.renderer)  硬解: \(media.hardwareDecoding)"),
        ].compactMap { $0 }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
        session.ui.showOSD(FL("媒体信息已复制"), symbol: "doc.on.doc")
    }
}
