import SwiftUI
import UniformTypeIdentifiers

// MARK: - Subtitle browser (字幕浏览器)

@MainActor
private final class SubtitleBrowserState: ObservableObject {
    @Published var cues: [SubtitleCue] = []
    @Published var query = ""
    @Published var loading = false
    @Published var error: String?
    var loadedTrack: FlayerTrackID?

    func load(session: FlayerSession) async {
        guard let track = session.model.selectedTracks[.subtitle] else {
            error = FL("请先选择一条文本字幕轨"); cues = []; return
        }
        guard track != loadedTrack || cues.isEmpty else { return }
        loading = true; error = nil
        defer { loading = false }
        do {
            let url = try await session.controller.exportSubtitleTrack(track)
            let document = try SubtitleParser.parse(url: url)
            cues = document.cues.sorted { $0.start < $1.start }
            loadedTrack = track
            if cues.isEmpty { error = FL("这条字幕没有可读取的文本（图形字幕无法浏览）") }
        } catch {
            self.error = (error as? FlayerError)?.message ?? error.localizedDescription
        }
    }
}

struct SubtitleBrowserView: View {
    @MainActor
    static func seekCue(_ cue: SubtitleCue, on session: FlayerSession) {
        session.controller.seek(.absolute(cue.start + session.model.subtitleDelay + 0.01))
    }

    let session: FlayerSession
    @StateObject private var state = SubtitleBrowserState()
    @StateObject private var height = FlayerLocal<CGFloat>(0)
    @Environment(\.flayerReduceMotion) private var reduceMotion

    var body: some View {
        let position = session.model.position - session.model.subtitleDelay
        let filtered = state.query.isEmpty ? state.cues : state.cues.filter { $0.text.localizedCaseInsensitiveContains(state.query) }
        let currentID = state.cues.last(where: { $0.start <= position && position <= $0.end })?.id
        RoomTitledScreen(title: FL("字幕浏览器"), close: { session.ui.overlay = .none }) {
            if state.loading {
                HStack(spacing: FlayerSpace.sm) { ProgressView().controlSize(.small); Text(FL("正在读取字幕…")).flayerFont(.surfaceBody).foregroundStyle(FlayerPalette.textSecondary) }
                    .frame(maxWidth: .infinity, minHeight: FlayerMetrics.emptyStateMinHeight)
            } else if state.cues.isEmpty {
                FlayerSheetEmpty(symbol: "text.quote", title: state.error ?? FL("请先选择一条文本字幕轨"))
            } else {
            FlayerField(placeholder: FL("搜索字幕文字"), text: $state.query, style: .search, autofocus: true)
            ScrollViewReader { proxy in
                FlayerScrollView {
                    // The band of light is where the film is.
                    RoomBeamList(selection: currentID) {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(filtered) { cue in
                                Button {
                                    Self.seekCue(cue, on: session)
                                } label: {
                                    HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.control) {
                                        Text(FlayerFormat.time(cue.start)).flayerFont(.roomCaption).monospacedDigit()
                                            .foregroundStyle(FlayerPalette.textTertiary)
                                            .frame(width: FlayerMetrics.cueTimeWidth, alignment: .leading)
                                        Text(flayerPlainSubtitle(cue.text)).flayerFont(.roomMeta)
                                            .foregroundStyle(FlayerPalette.textPrimary)
                                            .multilineTextAlignment(.leading)
                                        Spacer(minLength: 0)
                                    }
                                    .padding(.horizontal, RoomMetrics.beamLead).padding(.vertical, FlayerSpace.sm)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(RoomMetrics.beamRadius))).focusEffectDisabled()
                                .id(cue.id)
                                .roomBeamRow(cue.id)
                            }
                        }
                    }
                    .roomClosesBelow(height.value)
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height.value = $0 }
                .padding(.leading, -RoomMetrics.beamLead)
                .onChange(of: currentID) {
                    if state.query.isEmpty, let currentID { withAnimation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion)) { proxy.scrollTo(currentID, anchor: .center) } }
                }
            }
            HStack {
                Text(FL("\(state.cues.count) 条")).flayerFont(.roomCaption).monospacedDigit().foregroundStyle(FlayerPalette.textSecondary)
                Spacer()
                FlayerPillButton(title: FL("复制全部文字"), symbol: "doc.on.doc", style: .secondary) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(state.cues.map { flayerPlainSubtitle($0.text) }.joined(separator: "\n"), forType: .string)
                    session.ui.showOSD(FL("字幕文字已复制"), symbol: "doc.on.doc")
                }
            }
            .padding(.bottom, FlayerSpace.xl)
            }
        }
        .task(id: session.model.selectedTracks[.subtitle]) { await state.load(session: session) }
    }
}

// MARK: - Scene browser (时间 / 章节书签 / 字幕 场景浏览)

private struct SceneItem: Identifiable {
    let id: Int
    let time: Double
    let label: String
}

@MainActor
private final class SceneBrowserState: ObservableObject {
    @Published var items: [SceneItem] = []
    @Published var images: [Int: CGImage] = [:]
    @Published var note: String?

    func load(source: FlayerSceneSource, session: FlayerSession) async {
        let model = session.model
        guard let duration = model.duration, duration > 0 else { note = FL("当前媒体没有可浏览的时长"); return }
        switch source {
        case .time:
            let count = 24
            items = (0..<count).map { index in
                let t = duration * (Double(index) + 0.5) / Double(count)
                return SceneItem(id: index, time: t, label: FlayerFormat.time(t))
            }
        case .chapters:
            var entries = model.chapters.map { ($0.start, $0.title) } + model.bookmarks.map { ($0.time, FL("书签 · ") + $0.title) }
            entries.sort { $0.0 < $1.0 }
            items = entries.enumerated().map { SceneItem(id: $0.offset, time: $0.element.0, label: "\(FlayerFormat.time($0.element.0)) \($0.element.1)") }
            if items.isEmpty { note = FL("当前媒体没有章节或书签") }
        case .subtitles:
            guard let track = model.selectedTracks[.subtitle],
                  let url = try? await session.controller.exportSubtitleTrack(track),
                  let document = try? SubtitleParser.parse(url: url), !document.cues.isEmpty else {
                note = FL("请先选择文本字幕轨"); return
            }
            let cues = document.cues.sorted { $0.start < $1.start }
            let stride = max(1, cues.count / 48)
            items = cues.enumerated().filter { $0.offset % stride == 0 }.prefix(48).map { index, cue in
                SceneItem(id: index, time: cue.start + model.subtitleDelay, label: flayerPlainSubtitle(cue.text))
            }
        }
        guard model.capabilities.supportsThumbnails else { note = FL("当前媒体不支持缩略图预览"); return }
        for item in items {
            if Task.isCancelled { return }
            if let image = await session.controller.thumbnail(at: item.time, maxPixelWidth: 320) { images[item.id] = image }
        }
    }
}

struct SceneBrowserView: View {
    @MainActor
    static func seekScene(at time: Double, on session: FlayerSession) {
        session.controller.seek(.absolute(time))
        session.ui.overlay = .none
    }

    let session: FlayerSession
    let source: FlayerSceneSource
    @StateObject private var state = SceneBrowserState()

    var body: some View {
        RoomTitledScreen(title: source.title, close: { session.ui.overlay = .none }) {
            if let note = state.note, state.items.isEmpty {
                FlayerSheetEmpty(symbol: "square.grid.3x3", title: note)
            } else {
                if let note = state.note, state.images.isEmpty {
                    Text(note).flayerFont(.roomBody).foregroundStyle(FlayerPalette.textSecondary)
                }
                GeometryReader { proxy in
                    FlayerScrollView {
                        scenesGrid(width: proxy.size.width).flayerLayoutProbe("scenes.rows").roomClosesBelow(proxy.size.height, margin: FlayerSpace.xxl)
                    }
                }
            }
        }
        .task { await state.load(source: source, session: session) }
    }

    /// The columns that fit a width with thumbnails of at least `sceneThumbMinWidth`, and the width each gets.
    static func columns(innerWidth: CGFloat) -> (count: Int, width: CGFloat) {
        let gap = FlayerSpace.control
        let count = max(Int(((innerWidth + gap) / (FlayerMetrics.sceneThumbMinWidth + gap)).rounded(.down)), 1)
        return (count, max((innerWidth - gap * CGFloat(count - 1)) / CGFloat(count), 1))
    }

    /// Rows of fixed-width cells, not a lazy grid: there are at most 48, and their pictures arrive one by one.
    private func scenesGrid(width: CGFloat) -> some View {
        let layout = Self.columns(innerWidth: width)
        let rows = stride(from: 0, to: state.items.count, by: layout.count).map { Array(state.items[$0..<min($0 + layout.count, state.items.count)]) }
        return VStack(alignment: .leading, spacing: FlayerSpace.lg) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(alignment: .top, spacing: FlayerSpace.control) {
                    ForEach(row) { item in sceneCell(item).frame(width: layout.width, alignment: .topLeading) }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func sceneCell(_ item: SceneItem) -> some View {
        Button {
            Self.seekScene(at: item.time, on: session)
        } label: {
            VStack(alignment: .leading, spacing: FlayerSpace.xs) {
                SceneThumbnail(image: state.images[item.id])
                // One line, cut at its end: a long caption never pushes its tile out of line with the others.
                Text(item.label).flayerFont(.roomCaption).foregroundStyle(FlayerPalette.textSecondary)
                    .lineLimit(1).truncationMode(.tail)
            }
        }
        .buttonStyle(FlayerPressStyle(focusShape: .rounded(FlayerRadius.control))).focusEffectDisabled()
        .help(item.label)
    }
}

// MARK: - Favorites (收藏夹)

struct FavoritesView: View {
    let session: FlayerSession
    @ObservedObject var library: MediaLibrary
    @StateObject private var height = FlayerLocal<CGFloat>(0)

    var body: some View {
        RoomTitledScreen(title: FL("收藏夹"), close: { session.ui.overlay = .none }) {
            if library.favoriteItems.isEmpty {
                FlayerSheetEmpty(symbol: "star", title: FL("还没有收藏"), message: FL("播放时在“收藏 › 添加到收藏夹”收藏当前文件"))
            } else {
                FlayerScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(library.favoriteItems) { item in
                            let resume = session.ui.options.favoritesShowResume ? library.resumePosition(for: item.url) : nil
                            FlayerRow(title: item.title.isEmpty ? item.url.lastPathComponent : item.title,
                                      subtitle: [resume.map { FL("播放记忆点 ") + FlayerFormat.time($0) }, item.url.isFileURL ? item.url.deletingLastPathComponent().path : RemoteDriveRegistry.live.sourceLabel(for: item.url)]
                                        .compactMap { $0 }.joined(separator: " · "),
                                      symbol: "star.fill") {
                                session.ui.overlay = .none
                                session.open(.init(source: .url(item.url), startTime: resume))
                            } accessory: {
                                Button { library.removeFavorite(id: item.id) } label: {
                                    Image(systemName: "minus.circle").foregroundStyle(FlayerPalette.textTertiary)
                                }
                                .buttonStyle(FlayerPlainButtonStyle(focusShape: .circle)).focusEffectDisabled().help(FL("移出收藏夹")).accessibilityLabel(FL("移出收藏夹"))
                            }
                        }
                    }
                    .flayerLayoutProbe("favorites.rows")
                    .roomClosesBelow(height.value, margin: FlayerSpace.xxl)
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height.value = $0 }
            }
        }
        .onAppear { library.refreshFavorites() }
    }
}

// MARK: - File properties (属性)

struct FilePropertiesView: View {
    let session: FlayerSession
    let url: URL
    @Environment(\.flayerTextScale) private var textScale
    @Environment(\.flayerSnapshot) private var snapshot

    static func location(for url: URL, snapshot: FlayerSnapshotContext?) -> String {
        guard url.isFileURL else { return url.absoluteString }
        return snapshot?.propertiesFolder ?? url.deletingLastPathComponent().path
    }

    var body: some View {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .creationDateKey, .contentModificationDateKey, .contentTypeKey])
        let duration = session.controller.library.duration(for: url)
        let rows: [(label: String, value: String)] = [
            (FL("名称"), url.lastPathComponent),
            (FL("位置"), Self.location(for: url, snapshot: snapshot)),
            (FL("类型"), FlayerFileFacts.kind(extension: url.pathExtension, type: values?.contentType) ?? ""),
            (FL("大小"), values?.fileSize.map { FlayerFileFacts.size(Int64($0)) } ?? ""),
            (FL("时长"), duration > 0 ? FlayerFormat.time(duration) : ""),
            (FL("创建时间"), values?.creationDate.map(FlayerFileFacts.date) ?? ""),
            (FL("修改时间"), values?.contentModificationDate.map(FlayerFileFacts.date) ?? ""),
        ].filter { !$0.value.isEmpty }
        RoomDialogColumn(title: FL("属性")) { propertiesGrid(rows) } buttons: {
            if url.isFileURL {
                FlayerPillButton(title: FL("在访达中显示"), symbol: "folder", style: .secondary, size: .hero) {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            }
            FlayerPillButton(title: FL("关闭", context: "close"), style: .prominent, size: .hero, isCancel: true) { session.ui.overlay = .none }
                .flayerLayoutProbe("sheet.close")
        }
    }

    private func propertiesGrid(_ rows: [(label: String, value: String)]) -> some View { Self.grid(rows: rows, textScale: textScale) }

    /// The label column is as wide as the widest label (never narrower than the Chinese design's 70 pt) and a label never breaks inside
    /// a word (G1); the values take the rest and wrap.
    static func grid(rows: [(label: String, value: String)], textScale: CGFloat) -> some View {
        let font = FlayerFit.nsFont(.roomCaption, scale: textScale)
        let floor = max(FlayerMetrics.propertiesLabelWidth, rows.map { FlayerFit.widestUnbreakable(in: $0.label, font: font) }.max() ?? 0)
        return FlayerLabelValueGrid(labelFloor: floor, maxLabelShare: 0.4, columnSpacing: FlayerSpace.sm, rowSpacing: FlayerSpace.control) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                Text(row.label).flayerFont(.roomCaption).foregroundStyle(FlayerPalette.textSecondary)
                Text(row.value).flayerFont(.roomBody).foregroundStyle(FlayerPalette.textPrimary).textSelection(.enabled)
            }
        }
    }
}

/// Display text of a cue: ASS override blocks, HTML-like tags and escapes removed.
func flayerPlainSubtitle(_ raw: String) -> String {
    raw.replacingOccurrences(of: #"\{[^}]*\}"#, with: "", options: .regularExpression)
        .replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        .replacingOccurrences(of: "\\N", with: "\n")
        .replacingOccurrences(of: "\\n", with: "\n")
        .replacingOccurrences(of: "\\h", with: " ")
        .trimmingCharacters(in: .whitespacesAndNewlines)
}

/// The picture of a scene, cropped to the height of its row.
struct SceneThumbnail: View {
    let image: CGImage?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: FlayerRadius.sm, style: .continuous)
        ZStack {
            shape.fill(FlayerPalette.quietFill)
            if let image {
                Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fill)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(height: FlayerMetrics.sceneThumbHeight)
        .clipShape(shape)
        // The ground grows with a picture of another shape: only what is seen takes clicks.
        .contentShape(shape)
    }
}
