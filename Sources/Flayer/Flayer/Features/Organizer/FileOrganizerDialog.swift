import AppKit
import Combine
import SwiftUI

extension FlayerMetrics {
    /// The height of the scrolling lists of the organizer form: the files, the preview and the records.
    static let organizerListHeight: CGFloat = 300
    /// The width of the field that takes a file's new name (it grows with the interface text, up to a quarter).
    static let organizerNameFieldWidth: CGFloat = 220
}

/// The form that plans and carries out the renaming and moving of the files of a cinema source.
enum FileOrganizerDialog {
    /// The tab the form opens on: 整理文件 or 整理记录.
    enum StartPage: Equatable { case plan, history }

    private struct Open {
        let session: ObjectIdentifier
        let model: FileOrganizerModel
    }

    @MainActor private static var current: Open?

    /// Whether the form is open.
    @MainActor static var isOpen: Bool { current != nil }

    /// Opens the form for a local source of the cinema. Nothing happens while the file organizer (or the cinema it hangs under) is off.
    @MainActor static func present(session: FlayerSession, source: CinemaSource, window: NSWindow?, startOn: StartPage) {
        guard (session.attachedPreferences ?? .shared).value.allowsLocal(.fileOrganizer), current == nil else { return }
        let model = FileOrganizerModel(source: source, services: .live(session: session, source: source), startOn: startOn)
        current = Open(session: ObjectIdentifier(session), model: model)
        Task { @MainActor in
            var resize: AnyCancellable?
            let _: Void? = await FlayerDialog.run(window: window ?? session.window, width: FlayerMetrics.dialogWideWidth, presented: { panel in
                // The form is as tall as its page: the window follows when the page changes.
                resize = model.objectWillChange.sink { [weak panel] _ in
                    Task { @MainActor in
                        guard let panel, let content = panel.contentView else { return }
                        let size = content.fittingSize
                        if abs(size.height - content.frame.height) > 0.5 { panel.setContentSize(size) }
                    }
                }
                Task { await model.start() }
            }) { finish in
                model.onFinish = { finish(nil) }
                return FileOrganizerView(model: model)
            }
            resize?.cancel()
            await model.close()
            current = nil
            let prefs = (session.attachedPreferences ?? .shared).value
            if prefs.allowsLocal(.fileOrganizer), session.hasCinemaLoaded {
                await session.organizerRecovery.check(sources: session.cinema.sources)
            }
        }
    }

    /// Ends the form if it is open (the file organizer was switched off, or the cinema it hangs under). A write that is running ends first.
    @MainActor static func dismissIfOpen(session: FlayerSession) {
        guard let open = current, open.session == ObjectIdentifier(session) else { return }
        Task { await open.model.switchedOff() }
    }
}

extension FileOrganizerServices {
    /// Keep preview read-only. Only a confirmed first run registers a new Cinema folder.
    @MainActor static func live(session: FlayerSession, source: CinemaSource) -> FileOrganizerServices {
        FileOrganizerServices(open: {
            let url = try CinemaVolumeResolver().resolve(source)
            let library = session.controller.library
            let aliases = OrganizerLibraryIndex.variants(url.standardizedFileURL.path)
            let folder = library.folders.first { aliases.contains($0.url.standardizedFileURL.path) }
            let root = folder?.url ?? url.standardizedFileURL
            let organizer = try library.fileOrganizer(root: root, registered: folder) { [weak controller = session.controller] receipt in
                controller?.followOrganizer(receipt, root: root)
            }
            return Opened(organizer: organizer, root: root, recursive: folder?.recursive ?? true)
        }, rescan: {
            let id = source.id
            Task { await session.cinema.scanSource(id: id) }
        })
    }
}

// MARK: - Views

/// The whole form: one page at a time, in the layout of `FlayerDialogFrame` with the buttons of the page.
struct FileOrganizerView: View {
    @ObservedObject var model: FileOrganizerModel
    @Environment(\.flayerReduceMotion) private var reduceMotion

    var body: some View {
        content
            .animation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion), value: model.page)
            .onChange(of: model.announcement) { _, text in
                guard let text else { return }
                AccessibilityNotification.Announcement(text).post()
                model.clearAnnouncement()
            }
    }

    @ViewBuilder private var content: some View {
        switch model.page {
        case .checking: OrganizerCheckingPage(model: model)
        case .blocked(let title, let message): OrganizerBlockedPage(model: model, title: title, message: message)
        case .files: if model.tab == .history { OrganizerHistoryPage(model: model) } else { OrganizerFilesPage(model: model) }
        case .preview: if model.tab == .history { OrganizerHistoryPage(model: model) } else { OrganizerPreviewPage(model: model) }
        case .working(let work): OrganizerWorkingPage(work: work)
        case .result: OrganizerResultPage(model: model)
        }
    }
}

/// The names of the source in quotes, as the header of a page writes them.
private func quoted(_ name: String) -> String { "\u{201C}" + name + "\u{201D}" }

/// The layout every page shares. Where `FlayerDialog` shows it on the ground of the window (the room) it has the form of
/// `RoomDialogFrame`: a big title, what it is about, the content, one row of buttons. That frame itself knows two buttons only, and a page
/// here has up to three. In a panel of its own it keeps the icon block.
private struct OrganizerFrame<Content: View, Buttons: View>: View {
    let symbol: String
    let isWarning: Bool
    let title: String
    let message: String?
    let note: String?
    let content: Content
    let buttons: Buttons
    @Environment(\.flayerFamily) private var family

    init(symbol: String = "folder.badge.gearshape", isWarning: Bool = false, title: String, message: String? = nil, note: String? = nil,
         @ViewBuilder content: () -> Content, @ViewBuilder buttons: () -> Buttons) {
        self.symbol = symbol
        self.isWarning = isWarning
        self.title = title
        self.message = message
        self.note = note
        self.content = content()
        self.buttons = buttons()
    }

    var body: some View {
        if family == .room { room } else { panel }
    }

    /// The form grows after it has opened (the list, the preview, the result): in a low window the page scrolls and its buttons stay.
    private var room: some View {
        RoomDialogKeepingButtons {
            VStack(alignment: .leading, spacing: FlayerSpace.xl) {
                VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                    Text(title).flayerFont(.roomDialogTitle).foregroundStyle(FlayerPalette.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                    if let message, !message.isEmpty {
                        Text(message).flayerFont(.roomBody).lineSpacing(RoomMetrics.overviewLineSpacing).foregroundStyle(FlayerPalette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                content
                if let note {
                    Text(note).flayerFont(.roomCaption).foregroundStyle(FlayerPalette.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding([.horizontal, .top], FlayerSpace.xl)
        } buttons: {
            // Three buttons in a long language are wider than the page: then they stand one under the other.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: RoomMetrics.heroActionGap) { buttons }
                VStack(alignment: .leading, spacing: RoomMetrics.heroActionGap) { buttons }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // The content brings the space of its fade along, which is more than the gap between the two.
            .padding(.top, FlayerSpace.xl - RoomMetrics.dialogListFade)
            .padding([.horizontal, .bottom], FlayerSpace.xl)
        }
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.lg) {
            HStack(alignment: message == nil ? .center : .top, spacing: FlayerSpace.md) {
                Image(systemName: symbol)
                    .font(.flayerGlyph(FlayerMetrics.dialogIconGlyph, weight: .semibold))
                    .foregroundStyle(isWarning ? AnyShapeStyle(FlayerPalette.warning) : AnyShapeStyle(FlayerPalette.mark))
                    .frame(width: FlayerMetrics.actionIconTile, height: FlayerMetrics.actionIconTile)
                    .background(RoundedRectangle(cornerRadius: FlayerRadius.iconTile, style: .continuous).fill(FlayerPalette.selectedFill))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                    FlayerShortText(text: title, style: .sectionTitle)
                        .foregroundStyle(FlayerPalette.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                    if let message { FlayerDialogMessage(text: message) }
                }
                Spacer(minLength: 0)
            }
            content
            if let note {
                Text(note).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: FlayerSpace.sm) { buttons }
        }
        .padding(FlayerSpace.xl)
    }
}

/// A button of the row under a page: as tall as the buttons of the other dialogs on the ground, the usual size in a panel.
private struct OrganizerButton: View {
    let title: String
    var style: FlayerPillButton.Style = .secondary
    var isEnabled = true
    var isDefault = false
    var isCancel = false
    let action: () -> Void
    @Environment(\.flayerFamily) private var family

    var body: some View {
        FlayerPillButton(title: title, style: style, size: family == .room ? .hero : .regular, isEnabled: isEnabled, isDefault: isDefault,
                         isCancel: isCancel, action: action)
    }
}

/// The scrolling list of the files, the preview and the records. On the ground it is lines between two hairlines; in a panel it is a box.
private struct OrganizerList<Content: View>: View {
    let content: Content
    let edgeInset: CGFloat
    @Environment(\.flayerFamily) private var family

    init(edgeInset: CGFloat = 0, @ViewBuilder content: () -> Content) {
        self.content = content()
        self.edgeInset = edgeInset
    }

    var body: some View {
        let list = FlayerScrollView { content }
            .frame(height: FlayerMetrics.organizerListHeight)
            // Outside the viewport, so a last row at the visible limit keeps its breathing room without scrolling.
            .padding(.vertical, edgeInset)
        if family == .room {
            list
                // The names stand on the edge of the title; the rows bring the padding of a box.
                .padding(.horizontal, -FlayerSpace.md)
                .overlay(alignment: .top) { edge }
                .overlay(alignment: .bottom) { edge }
        } else {
            list
                .background(RoundedRectangle(cornerRadius: FlayerRadius.control, style: .continuous).fill(FlayerPalette.quietFill))
                .clipShape(RoundedRectangle(cornerRadius: FlayerRadius.control, style: .continuous))
        }
    }

    private var edge: some View {
        Rectangle().fill(FlayerPalette.hairline).frame(height: FlayerMetrics.hairlineWidth).allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// Quiet bars where a list is still coming.
private struct OrganizerSkeleton: View {
    let visible: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.md) {
            ForEach(0..<3, id: \.self) { index in
                RoundedRectangle(cornerRadius: FlayerRadius.xs, style: .continuous)
                    .fill(FlayerPalette.quietFill)
                    .frame(height: 14)
                    .frame(maxWidth: index == 1 ? 260 : .infinity, alignment: .leading)
            }
        }
        .padding(FlayerSpace.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .opacity(visible ? 1 : 0)
        .accessibilityHidden(true)
    }
}

private struct OrganizerTabs: View {
    @ObservedObject var model: FileOrganizerModel

    var body: some View {
        FlayerFittingSegmented(label: FL("整理文件"),
                               selection: Binding(get: { model.tab }, set: { next in Task { await model.showTab(next) } }),
                               items: [FlayerSegmentItem(value: FileOrganizerModel.Tab.plan, title: FL("整理文件")),
                                       FlayerSegmentItem(value: FileOrganizerModel.Tab.history, title: FL("整理记录"))])
    }
}

private func closeAction(_ model: FileOrganizerModel) -> () -> Void { { Task { await model.close() } } }

// MARK: Checking, blocked, working

private struct OrganizerCheckingPage: View {
    @ObservedObject var model: FileOrganizerModel

    var body: some View {
        OrganizerFrame(title: FL("整理文件"), message: quoted(model.source.name), note: FL("正在检查文件夹…")) {
            OrganizerList { OrganizerSkeleton(visible: model.skeletonVisible) }
        } buttons: {
            Spacer()
            OrganizerButton(title: FL("取消"), style: .secondary, isCancel: true, action: closeAction(model))
        }
    }
}

private struct OrganizerBlockedPage: View {
    @ObservedObject var model: FileOrganizerModel
    let title: String
    let message: String?

    var body: some View {
        OrganizerFrame(symbol: "exclamationmark.triangle", isWarning: true, title: title, message: message) {
            EmptyView()
        } buttons: {
            Spacer()
            OrganizerButton(title: FL("关闭", context: "close"), style: .prominent, isDefault: true, isCancel: true, action: closeAction(model))
        }
    }
}

private struct OrganizerWorkingPage: View {
    let work: FileOrganizerModel.Work
    @Environment(\.flayerFamily) private var family

    private var title: String {
        switch work {
        case .executing(let count): return FL("正在整理 \(count) 个文件…")
        case .undoing: return FL("正在撤回…")
        case .recovering: return FL("正在处理…")
        }
    }

    var body: some View {
        OrganizerFrame(title: title, message: FL("请不要退出 Flayer，也不要拔出磁盘。")) {
            ProgressView().controlSize(.small)
                .frame(maxWidth: .infinity, alignment: .leading)
                // Match the text column of OrganizerFrame, not the left edge of the icon tile a panel has.
                .padding(.leading, family == .room ? 0 : FlayerMetrics.actionIconTile + FlayerSpace.md)
                .accessibilityLabel(title)
        } buttons: {
            EmptyView()
        }
    }
}

// MARK: Files page

private struct OrganizerFilesPage: View {
    @ObservedObject var model: FileOrganizerModel
    @Environment(\.flayerTextScale) private var textScale

    private var isQuarantine: Bool { model.mode == .quarantine }

    private var primaryTitle: String {
        if model.isPreviewing { return FL("正在预览…") }
        return isQuarantine ? FL("预览") : FL("预览更改")
    }

    var body: some View {
        OrganizerFrame(title: isQuarantine ? FL("选择要移到隔离区的文件") : FL("整理文件"),
                       message: isQuarantine ? FL("选中的文件会移到这个来源里的隐藏文件夹，可以整批撤回。Flayer 不会永久删除文件。")
                                             : FL("选择要改名或移动的文件，改好新名称后预览。确认前不会改动任何文件。"),
                       note: model.checkedLine + " · " + model.changeLine) {
            VStack(alignment: .leading, spacing: FlayerSpace.lg) {
                if !isQuarantine { OrganizerTabs(model: model) }
                filterRow
                list
                if !isQuarantine, model.allowsFolders { destinationRows }
                messages
            }
            // While the preview is asked for the content stands still; 取消 stays at hand (spec 1.3, P1 busy).
            .disabled(model.isPreviewing)
        } buttons: {
            Spacer()
            OrganizerButton(title: FL("取消"), style: .secondary, isCancel: true, action: closeAction(model))
            OrganizerButton(title: primaryTitle, style: .prominent, isEnabled: model.canPreview && !model.isPreviewing, isDefault: true, action: preview)
        }
    }

    private func preview() { Task { await model.requestPreview() } }

    private var filterRow: some View {
        HStack(spacing: FlayerSpace.md) {
            FlayerField(placeholder: FL("筛选文件"), text: $model.filter, style: .search)
                .onKeyPress(.escape) {
                    guard !model.filter.isEmpty else { return .ignored }
                    model.filter = ""
                    return .handled
                }
            if !isQuarantine {
                Toggle(FL("字幕跟着视频一起改名"), isOn: $model.followsSubtitles)
                    .toggleStyle(.checkbox)
                    .flayerFont(.body)
                    .fixedSize()
            }
        }
    }

    @ViewBuilder private var list: some View {
        OrganizerList(edgeInset: model.files.isEmpty ? 0 : FlayerSpace.xs) {
            switch model.listing {
            case .loading:
                OrganizerSkeleton(visible: model.skeletonVisible)
            case .failed(let message):
                FlayerEmptyState(symbol: "exclamationmark.triangle", title: FL("无法读取这个文件夹"), message: message, actionTitle: FL("重试"),
                                 action: { Task { await model.loadListing() } }, minHeight: FlayerMetrics.organizerListHeight)
            case .loaded:
                if model.files.isEmpty {
                    FlayerEmptyState(symbol: "folder", title: FL("这个文件夹里没有视频或字幕文件"), message: FL("只能整理视频和字幕文件。把文件放进这个文件夹后再试。"),
                                     minHeight: FlayerMetrics.organizerListHeight)
                } else {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if model.isListTruncated {
                            FlayerInlineNotice(text: FL("文件太多，只列出了前 5000 个。用筛选找到要整理的文件。")).padding(FlayerSpace.sm)
                        }
                        if model.filterMatchesNothing {
                            Text(FL("没有符合筛选的文件")).flayerFont(.body).foregroundStyle(FlayerPalette.textSecondary).padding(FlayerSpace.lg)
                        }
                        ForEach(model.rows) { row in
                            OrganizerFileRow(model: model, row: row, isQuarantine: isQuarantine, submit: preview)
                        }
                    }
                }
            }
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "a")) { press in
            guard press.modifiers.contains(.command) else { return .ignored }
            model.checkAllShown()
            return .handled
        }
    }

    @ViewBuilder private var destinationRows: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.sm) {
            FlayerChoiceRow(label: FL("移到"), selection: Binding(get: { model.destination }, set: { model.setDestination($0) }),
                            items: destinationItems, preferPopup: true) {
                Text(FL("移到")).flayerFont(.body).foregroundStyle(FlayerPalette.textPrimary)
            }
            // Align the painted plate rather than the compact pop-up's measurement reserve.
            // The reserve grows when the chevron and the text scale at different rates.
            .padding(.trailing, -popupReserve)
            if model.destination == .newFolder {
                FlayerField(placeholder: FL("新文件夹名称"), text: $model.newFolderName, minHeight: FlayerMetrics.compactFieldHeight,
                            isInvalid: model.problem == .emptyName || model.problem == .illegalCharacter || model.problem == .leadingDot,
                            onSubmit: preview)
            }
        }
    }

    private var popupReserve: CGFloat {
        if textScale >= FlayerTextSize.largest.scale { return FlayerSpace.sm }
        if textScale >= FlayerTextSize.larger.scale { return FlayerSpace.xs }
        return FlayerSpace.xxs
    }

    private var destinationItems: [FlayerSegmentItem<FileOrganizerModel.DestinationChoice>] {
        var items = [FlayerSegmentItem(value: FileOrganizerModel.DestinationChoice.original, title: FL("原文件夹"))]
        items += model.folders.map { FlayerSegmentItem(value: FileOrganizerModel.DestinationChoice.folder($0), title: $0) }
        items.append(FlayerSegmentItem(value: .newFolder, title: FL("新文件夹…"), startsSection: true))
        return items
    }

    @ViewBuilder private var messages: some View {
        if model.checkedCount > 0, let problem = model.problem { FlayerFormMessage(text: problem.text) }
        if model.isAtLimit { FlayerFormMessage(text: FL("一次最多整理 128 个文件")) }
        if let message = model.requestMessage { FlayerFormMessage(text: message) }
    }
}

/// One file of the list: its checkbox, and once checked the field of its new name and the subtitles that follow it.
private struct OrganizerFileRow: View {
    @ObservedObject var model: FileOrganizerModel
    let row: FileOrganizerRules.File
    let isQuarantine: Bool
    let submit: () -> Void
    @Environment(\.flayerTextScale) private var textScale
    @Environment(\.flayerReduceMotion) private var reduceMotion

    private var isChecked: Bool { model.isChecked(row) }

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
            if textScale >= FlayerTextSize.larger.scale {
                VStack(alignment: .leading, spacing: FlayerSpace.xs) {
                    checkbox
                    if isChecked, !isQuarantine { nameField.padding(.leading, FlayerSpace.xl) }
                }
            } else {
                HStack(spacing: FlayerSpace.md) {
                    checkbox
                    Spacer(minLength: FlayerSpace.sm)
                    if isChecked, !isQuarantine { nameField }
                }
            }
            if isChecked {
                ForEach(model.companions(of: row)) { subtitle in companionLine(subtitle) }
            }
        }
        .padding(.horizontal, FlayerSpace.md)
        .padding(.vertical, FlayerSpace.xs)
        .frame(minHeight: 34)
        .animation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion), value: isChecked)
    }

    private var checkbox: some View {
        Toggle(isOn: Binding(get: { isChecked }, set: { model.setChecked(row, $0) })) {
            VStack(alignment: .leading, spacing: 0) {
                Text(row.name).flayerFont(.rowLabel).foregroundStyle(FlayerPalette.textPrimary).lineLimit(1).truncationMode(.middle)
                if !row.folder.isEmpty {
                    Text(row.folder + "/").flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1).truncationMode(.middle)
                }
            }
        }
        .toggleStyle(.checkbox)
        .disabled(!model.canCheck(row))
        .accessibilityLabel(FL("选择 \(verbatim: row.name)"))
        .help(row.path)
    }

    private var nameField: some View {
        HStack(spacing: FlayerSpace.xxs) {
            FlayerField(placeholder: FL("\(verbatim: row.name) 的新名称"),
                        text: Binding(get: { model.stem(of: row) }, set: { model.setStem($0, for: row) }),
                        minHeight: FlayerMetrics.compactFieldHeight, isInvalid: model.isInvalid(row), onSubmit: submit)
                .frame(width: FlayerMetrics.widened(FlayerMetrics.organizerNameFieldWidth, scale: textScale))
                .layoutPriority(1)
            if !row.ext.isEmpty {
                Text("." + row.ext).flayerFont(.body).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    // Most extensions are as wide as this, so the fields of the rows start and end on the same edges.
                    .frame(minWidth: FlayerMetrics.widened(44, scale: textScale), alignment: .leading)
                    .layoutPriority(2)
            }
        }
    }

    private func companionLine(_ subtitle: FileOrganizerRules.File) -> some View {
        let renamed = FileOrganizerRules.renamedCompanion(subtitle, video: row, newStem: model.stem(of: row))
        return HStack(spacing: FlayerSpace.xs) {
            Image(systemName: "arrow.turn.down.right").flayerFont(size: FlayerGlyph.sm).foregroundStyle(FlayerPalette.textTertiary).accessibilityHidden(true)
            if isQuarantine || renamed == subtitle.name {
                Text(subtitle.name).lineLimit(1).truncationMode(.middle)
            } else {
                Text(subtitle.name).lineLimit(1).truncationMode(.middle)
                Image(systemName: "arrow.right").flayerFont(size: FlayerGlyph.sm).accessibilityHidden(true)
                Text(renamed).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 0)
        }
        .flayerFont(.cardCaption)
        .foregroundStyle(FlayerPalette.textTertiary)
        .padding(.leading, FlayerSpace.xl)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(isQuarantine ? subtitle.name : FL("\(verbatim: subtitle.name) 改为 \(verbatim: renamed)"))
    }
}

// MARK: Preview page

struct OrganizerPreviewPage: View {
    @ObservedObject var model: FileOrganizerModel

    private var preview: FileOrganizerModel.PreviewState? { model.preview }
    private var isQuarantine: Bool { preview?.action == .trash }
    private var isExpired: Bool { preview?.isExpired ?? true }
    private var count: Int { preview?.rows.count ?? 0 }

    var body: some View {
        OrganizerFrame(symbol: isQuarantine ? "archivebox" : "folder.badge.gearshape", isWarning: isQuarantine,
                       title: isQuarantine ? FL("把 \(count) 个文件移到可恢复的隔离区？") : FL("预览更改"),
                       message: isQuarantine ? FL("这些文件会移到这个来源里的隐藏文件夹，影院和播放列表里不再显示。可以在“整理记录”里整批撤回。Flayer 不会永久删除文件。")
                                             : FL("以下 \(count) 个文件会被改名或移动。确认前不会改动任何文件。")) {
            VStack(alignment: .leading, spacing: FlayerSpace.lg) {
                if !isQuarantine { OrganizerTabs(model: model) }
                if isExpired {
                    FlayerInlineNotice(text: FL("预览已过期，请重新预览。"), actions: [FlayerNoticeAction(title: FL("重新预览"), action: rePreview)])
                }
                OrganizerList {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(preview?.rows ?? []) { row in OrganizerPreviewRow(row: row) }
                    }
                }
                footnote
                if let message = model.requestMessage { FlayerFormMessage(text: message) }
            }
            .disabled(model.isPreviewing)
            .flayerLayoutProbe("organizer.preview.content")
        } buttons: {
            if isQuarantine {
                quarantineButtons
            } else {
                backButton
                Spacer()
                OrganizerButton(title: FL("取消"), style: .secondary, isCancel: true, action: closeAction(model))
                OrganizerButton(title: FL("整理 \(count) 个文件"), style: .prominent, isEnabled: !isExpired && !model.isPreviewing, isDefault: true, action: confirm)
            }
        }
        .background {
            if isQuarantine {
                Button(FL("取消"), action: closeAction(model)).keyboardShortcut(.cancelAction).opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
            }
        }
    }

    private var backButton: some View {
        OrganizerButton(title: FL("返回修改"), style: .ghost, isEnabled: !model.isPreviewing, action: { Task { await model.backToEdit() } })
            .environment(\.flayerGhostPillAlignsEdges, .leading)
    }

    // As on the result page, let the ghost button take its own line before any label is cut.
    var quarantineButtons: some View {
        // Return answers with the visible cancel button; Escape is handled by the same action above.
        let cancel = OrganizerButton(title: FL("取消"), style: .secondary, isDefault: true, action: closeAction(model))
        let move = OrganizerButton(title: FL("移到隔离区"), style: .destructiveConfirm, isEnabled: !isExpired && !model.isPreviewing, action: confirm)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: FlayerSpace.sm) {
                backButton.fixedSize()
                Spacer(minLength: 0)
                cancel.fixedSize()
                move.fixedSize()
            }
            VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                backButton
                FlayerAdaptivePair { cancel } second: { move }
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func confirm() { Task { await model.execute() } }
    private func rePreview() { Task { await model.requestPreview() } }

    private var footnote: some View {
        TimelineView(.periodic(from: .now, by: 15)) { context in
            let parts = footnoteParts(now: context.date)
            Text(parts.joined(separator: " · ")).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
        }
    }

    private func footnoteParts(now: Date) -> [String] {
        var parts: [String] = []
        if let missing = preview?.missingParents, !missing.isEmpty { parts.append(FileOrganizerRules.newFoldersText(missing.count)) }
        if !isExpired { parts.append(model.validityText(now: now)) }
        return parts
    }
}

private struct OrganizerPreviewRow: View {
    let row: FileOrganizerModel.PreviewRow

    private var target: String { row.to ?? FL("隔离区") }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: FlayerSpace.sm) {
                path(row.from)
                arrow
                path(target)
                badge
            }
            VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                path(row.from)
                HStack(spacing: FlayerSpace.xs) { arrow; path(target); badge }.padding(.leading, FlayerSpace.md)
            }
        }
        .padding(.horizontal, FlayerSpace.md)
        .padding(.vertical, FlayerSpace.xs)
        .frame(minHeight: 34, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(FL("\(verbatim: row.from) 改为 \(verbatim: target)"))
        .accessibilityValue(row.isInNewFolder ? FL("新文件夹") : "")
    }

    private func path(_ text: String) -> some View {
        Text(text).flayerFont(.callout).foregroundStyle(FlayerPalette.textPrimary).lineLimit(1).truncationMode(.middle).help(text)
    }

    private var arrow: some View {
        Image(systemName: "arrow.right").flayerFont(size: FlayerGlyph.sm).foregroundStyle(FlayerPalette.textTertiary).accessibilityHidden(true)
    }

    @ViewBuilder private var badge: some View {
        if row.isInNewFolder { FlayerBadge(text: FL("新文件夹"), tone: .info) }
    }
}

// MARK: Result page

private struct OrganizerResultPage: View {
    @ObservedObject var model: FileOrganizerModel

    var body: some View {
        let outcome = model.outcome ?? FileOrganizerModel.Outcome(kind: .failure, title: "")
        OrganizerFrame(symbol: outcome.kind == .success ? "checkmark.circle" : "exclamationmark.triangle",
                       isWarning: outcome.kind != .success,
                       title: outcome.title, message: outcome.message) {
            EmptyView()
        } buttons: {
            // The ghost button's title is long in some languages: when it does not fit beside the others it takes a line of its own.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: FlayerSpace.sm) { ghost(outcome); Spacer(); mainButtons(outcome) }
                VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                    if outcome.canQuarantine { ghost(outcome) }
                    HStack(spacing: FlayerSpace.sm) { Spacer(); mainButtons(outcome) }
                }
            }
            .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder private func ghost(_ outcome: FileOrganizerModel.Outcome) -> some View {
        if outcome.canQuarantine {
            OrganizerButton(title: FL("移到可恢复的隔离区…"), style: .ghost, action: { model.enterQuarantineMode() })
        }
    }

    @ViewBuilder private func mainButtons(_ outcome: FileOrganizerModel.Outcome) -> some View {
        if outcome.recover != nil {
            OrganizerButton(title: FL("稍后处理"), style: .secondary, isCancel: true, action: closeAction(model))
            OrganizerButton(title: FL("继续处理"), style: .prominent, isDefault: true, action: { Task { await model.recoverResult() } })
        } else if outcome.canEdit {
            OrganizerButton(title: FL("返回修改"), style: .secondary, action: { Task { await model.backToEdit() } })
            OrganizerButton(title: FL("关闭", context: "close"), style: .prominent, isDefault: true, isCancel: true, action: closeAction(model))
        } else if outcome.kind == .failure {
            OrganizerButton(title: FL("关闭", context: "close"), style: .prominent, isDefault: true, isCancel: true, action: closeAction(model))
        } else {
            if outcome.undoable != nil {
                OrganizerButton(title: FL("撤回"), style: .secondary, action: { Task { await model.undoResult() } })
            }
            OrganizerButton(title: FL("完成"), style: .prominent, isDefault: true, isCancel: true, action: closeAction(model))
        }
    }
}

// MARK: History page

/// The inline alternative presents one width to ViewThatFits. Only that list's title/action rows
/// decide whether it fits; error notes and expanded paths wrap at the width actually offered.
struct LibraryToolsInlineList: Layout {
    let requiredWidth: CGFloat

    static func candidateWidth(required: CGFloat, proposed: CGFloat?) -> CGFloat {
        guard let proposed, proposed.isFinite else { return required }
        return max(proposed, required)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = Self.candidateWidth(required: requiredWidth, proposed: proposal.width)
        let height = subviews.first?.sizeThatFits(.init(width: width, height: proposal.height)).height ?? 0
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading,
                              proposal: .init(width: bounds.width, height: proposal.height))
    }
}

/// Match the compact pill and badge in these two library-tool sheets using their actual type styles.
enum LibraryToolsRowFitting {
    static func compactPillWidth(_ titles: [String], scale: CGFloat, minimum: CGFloat = 0) -> CGFloat {
        let font = FlayerFit.nsFont(.cardCaption, scale: scale, emphasized: true)
        return max(minimum, (titles.map { FlayerFit.textWidth($0, font: font) }.max() ?? 0) + 2 * FlayerMetrics.chipPadding)
    }

    static func badgeWidth(_ title: String, scale: CGFloat) -> CGFloat {
        let width = FlayerFit.textWidth(title, font: FlayerFit.nsFont(.micro, scale: scale))
        return ceil(width + 0.3 * CGFloat(title.count)) + 2 * FlayerSpace.gap
    }
}

@MainActor
enum OrganizerHistoryPresentation {
    static func summary(_ row: FileOrganizerModel.HistoryRow) -> String {
        row.action == .trash ? FL("移到隔离区 \(row.count) 个文件") : FL("改名或移动 \(row.count) 个文件")
    }

    static func badge(_ row: FileOrganizerModel.HistoryRow) -> (text: String, tone: FlayerBadge.Tone)? {
        if row.isUndone { return (FL("已撤回"), .neutral) }
        if row.isUnfinished { return (FL("未完成"), .warning) }
        if row.inQuarantine { return (FL("在隔离区"), .info) }
        return nil
    }

    static func actionTitle(_ row: FileOrganizerModel.HistoryRow, busy: Bool) -> String? {
        if row.isUnfinished { return busy ? FL("正在处理…") : FL("继续处理") }
        if row.canUndo { return busy ? FL("正在撤回…") : FL("撤回") }
        return nil
    }

    static var actionTitles: [String] { [FL("继续处理"), FL("正在处理…"), FL("撤回"), FL("正在撤回…")] }

    static func inlineWidth(_ rows: [FileOrganizerModel.HistoryRow], scale: CGFloat) -> CGFloat {
        let font = FlayerFit.nsFont(.callout, scale: scale)
        let action = LibraryToolsRowFitting.compactPillWidth(actionTitles, scale: scale, minimum: 44)
        return rows.map { row in
            let labels = FlayerFit.textWidth(row.dateText, font: font) + FlayerSpace.sm
                + FlayerFit.textWidth(summary(row), font: font)
            let badgeWidth = badge(row).map { FlayerSpace.sm + LibraryToolsRowFitting.badgeWidth($0.text, scale: scale) } ?? 0
            let actionWidth = row.isUnfinished || row.canUndo ? 3 * FlayerSpace.sm + action : 0
            return 2 * FlayerSpace.md + labels + badgeWidth + actionWidth
        }.max() ?? 0
    }

    static func doneStyle(_ history: FileOrganizerModel.HistoryState) -> FlayerPillButton.Style {
        if case .loaded(let rows) = history, rows.contains(where: \.isUnfinished) { return .secondary }
        return .prominent
    }
}

struct OrganizerHistoryPage: View {
    @ObservedObject var model: FileOrganizerModel
    @Environment(\.flayerTextScale) private var scale

    var body: some View {
        OrganizerFrame(title: FL("整理文件"), message: quoted(model.source.name)) {
            VStack(alignment: .leading, spacing: FlayerSpace.lg) {
                OrganizerTabs(model: model)
                OrganizerList {
                    switch model.history {
                    case .loading:
                        OrganizerSkeleton(visible: model.skeletonVisible)
                    case .failed(let message):
                        FlayerEmptyState(symbol: "exclamationmark.triangle", title: FL("无法读取整理记录"), message: message, actionTitle: FL("重试"),
                                         action: { Task { await model.loadHistory() } }, minHeight: FlayerMetrics.organizerListHeight)
                    case .loaded(let rows):
                        if rows.isEmpty {
                            FlayerEmptyState(symbol: "clock.arrow.circlepath", title: FL("还没有整理记录"),
                                             message: FL("在这个来源里整理过的文件会列在这里，可以整批撤回。"), minHeight: FlayerMetrics.organizerListHeight)
                        } else {
                            ScrollViewReader { proxy in
                                ViewThatFits(in: .horizontal) {
                                    LibraryToolsInlineList(requiredWidth: OrganizerHistoryPresentation.inlineWidth(rows, scale: scale)) {
                                        historyRows(rows, inline: true)
                                    }
                                    historyRows(rows, inline: false)
                                }
                                .onAppear { if let id = model.focusReceipt { proxy.scrollTo(id, anchor: .center) } }
                            }
                        }
                    }
                }
            }
        } buttons: {
            Spacer()
            OrganizerButton(title: FL("完成"), style: OrganizerHistoryPresentation.doneStyle(model.history),
                             isDefault: true, isCancel: true, action: closeAction(model))
        }
    }

    func historyRows(_ rows: [FileOrganizerModel.HistoryRow], inline: Bool) -> some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(rows) { row in OrganizerHistoryRow(model: model, row: row, inline: inline).id(row.id) }
        }
    }
}

private struct OrganizerHistoryRow: View {
    @ObservedObject var model: FileOrganizerModel
    let row: FileOrganizerModel.HistoryRow
    let inline: Bool
    /// Opened from the notice of an unfinished run (1.3 H): the row's button takes the keyboard focus.
    @FocusState private var continueFocused: Bool

    private var summary: String { OrganizerHistoryPresentation.summary(row) }

    private var isExpanded: Bool { model.expanded.contains(row.id) }
    private var isBusy: Bool { model.busyReceipt == row.id }
    private var othersBusy: Bool { model.busyReceipt != nil && !isBusy }

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.xs) {
            if inline {
                HStack(spacing: FlayerSpace.sm) {
                    HStack(spacing: FlayerSpace.sm) { headline; badge }
                    Spacer(minLength: FlayerSpace.sm)
                    trailingButton
                }
            } else {
                VStack(alignment: .leading, spacing: FlayerSpace.xs) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: FlayerSpace.sm) { headline; badge }
                        // Long date and summary may need their own lines; the action is below both in either case.
                        VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                            dateText
                            summaryText.fixedSize(horizontal: false, vertical: true)
                            badge
                        }
                    }
                    trailingButton
                }
            }
            if row.isUnfinished {
                Text(FL("上次整理在完成前中断了。继续处理会把能安全退回的文件退回原处，或补上记录。"))
                    .flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
            if let message = model.rowMessages[row.id] { FlayerFormMessage(text: message) }
            FlayerPillButton(title: isExpanded ? FL("收起") : FL("显示文件"), symbol: isExpanded ? "chevron.down" : "chevron.right", style: .ghost, size: .compact,
                             action: { model.toggleExpanded(row.id) })
            if isExpanded {
                VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                    ForEach(row.entries) { entry in
                        HStack(spacing: FlayerSpace.xs) {
                            Text(entry.from).lineLimit(1).truncationMode(.middle)
                            Image(systemName: "arrow.right").flayerFont(size: FlayerGlyph.sm).accessibilityHidden(true)
                            Text(entry.to ?? FL("隔离区")).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 0)
                        }
                        .flayerFont(.cardCaption)
                        .foregroundStyle(FlayerPalette.textSecondary)
                    }
                }
                .padding(.leading, FlayerSpace.md)
            }
        }
        .padding(.horizontal, FlayerSpace.md)
        .padding(.vertical, FlayerSpace.sm)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .topLeading)
        .overlay(alignment: .bottom) { Rectangle().fill(FlayerPalette.hairline).frame(height: FlayerMetrics.hairlineWidth) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(row.dateText + ", " + summary)
        .accessibilityValue(badgeText ?? "")
    }

    private var headline: some View {
        HStack(spacing: FlayerSpace.sm) { dateText; summaryText.lineLimit(1) }
    }

    private var dateText: some View {
        Text(row.dateText).flayerFont(.callout).foregroundStyle(FlayerPalette.textSecondary)
    }

    private var summaryText: some View { Text(summary).flayerFont(.callout).foregroundStyle(FlayerPalette.textPrimary) }

    private var badgeText: String? { OrganizerHistoryPresentation.badge(row)?.text }

    @ViewBuilder private var badge: some View {
        if let badge = OrganizerHistoryPresentation.badge(row) { FlayerBadge(text: badge.text, tone: badge.tone) }
    }

    @ViewBuilder private var trailingButton: some View {
        if let title = OrganizerHistoryPresentation.actionTitle(row, busy: isBusy) {
            let reserved = inline ? OrganizerHistoryPresentation.actionTitles : []
            if row.isUnfinished {
                FlayerPillButton(title: title, style: .prominent, size: .compact, isEnabled: !isBusy && !othersBusy,
                                 reservedTitles: reserved, minWidth: 44, action: { Task { await model.recoverRow(row.id) } })
                    .fixedSize(horizontal: true, vertical: false)
                    .focused($continueFocused)
                    .onAppear { if model.focusReceipt == row.id { continueFocused = true } }
            } else {
                FlayerPillButton(title: title, style: .secondary, size: .compact, isEnabled: !isBusy && !othersBusy,
                                 reservedTitles: reserved, minWidth: 44, action: { Task { await model.undoRow(row.id) } })
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
    }
}
