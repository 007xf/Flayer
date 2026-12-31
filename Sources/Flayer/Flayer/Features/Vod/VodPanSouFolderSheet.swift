import SwiftUI

/// The choice of the folder a share is saved to.
struct VodPanSouFolderSheet: View {
    let browser: VodPanSouFolderBrowser
    let rows: Int
    var body: some View {
        VodPanSouFolderForm(listing: browser.listing, actions: browser.actions, rows: rows)
    }
}

/// The folder window over its values. Every part has a fixed height: the window does not move while the folders are read.
struct VodPanSouFolderForm: View {
    let listing: VodPanSouFolderListing
    let actions: VodPanSouFolderActions
    var rows = Self.listRows
    /// What VoiceOver is given to say.
    var announce: (String) -> Void = { AccessibilityNotification.Announcement($0).post() }
    @Environment(\.flayerTextScale) private var textScale

    static let listRows = 7
    static let fewestRows = 3

    /// The height the dialog has: that of the window it lies over, or of the screen where it is a window of its own.
    @MainActor static func room(in window: NSWindow?) -> CGFloat {
        let screen = HandoffSheetPresenter.visibleScreenHeight(of: window)
        guard case .over(let host) = FlayerDialog.place(for: window) else { return screen }
        return min(host.contentLayoutRect.maxY, screen)
    }

    /// The rows the list opens with: seven, fewer where the dialog would be higher than there is room for. In a window that is too low
    /// even for the fewest, what is above the buttons scrolls.
    static func listRows(for listing: VodPanSouFolderListing, screenHeight: CGFloat) -> Int {
        let window = FlayerDialog.hostingView(width: FlayerMetrics.dialogWidth, content: VodPanSouFolderForm(listing: listing, actions: .init()))
        let excess = window.fittingSize.height - screenHeight
        let row = FlayerMetrics.rowHeight * max(1, FlayerTextSize.effectiveScale(FlayerPreferencesStore.shared.value.interfaceTextSize))
        return excess <= 0 ? listRows : max(fewestRows, listRows - Int((excess / row).rounded(.up)))
    }

    /// Half a row less than `rows`, which leaves the last one cut where the list goes on.
    static func listHeight(rows: Int, scale: CGFloat) -> CGFloat { (CGFloat(rows) - 0.5) * FlayerMetrics.rowHeight * max(1, scale) }

    /// The name of the folder at the end of a path.
    static func folderName(_ location: String) -> String { location.split(separator: "/").last.map(String.init) ?? location }
    static func arrival(_ listing: VodPanSouFolderListing) -> String {
        [FL("\(verbatim: folderName(listing.location))，\(listing.folders.count) 个文件夹"), listing.skippedNote].compactMap { $0 }.joined(separator: "\n")
    }
    /// What stands where no folder is listed. Folders whose names cannot be shown are there all the same.
    static func emptyNote(_ listing: VodPanSouFolderListing) -> String? {
        listing.folders.isEmpty && !listing.hasMore ? listing.skippedNote ?? FL("这里还没有文件夹。") : nil
    }

    var body: some View {
        FlayerDialogFrame(title: FL("存到哪个文件夹？"), symbol: "folder", message: FL("选好后会记住，下次可以在确认时更改。"),
                          confirmTitle: FL("存到这里"), canConfirm: listing.canChoose, onCancel: actions.cancel, onConfirm: actions.choose) {
            remembered
            place
            VodPanSouCandidateCard(padding: 0) { list }
                .flayerLayoutProbe("vodPanSou.folderBox")
            newFolder
            messageArea
        }
        .onChange(of: listing.reading) { _, reading in
            switch reading {
            case .busy: break
            case .done: announce(Self.arrival(listing))
            case .failed(let text): announce(text)
            }
        }
        .onChange(of: listing.message) { old, new in
            if let text = Self.spoken(new, after: old) { announce(text) }
        }
        .onChange(of: listing.nextPageFailures) {
            if let problem = listing.nextPageProblem { announce(problem) }
        }
    }

    /// What VoiceOver says about a new message. Why 存到这里 waits is said when the first letter of a name is typed, not after a warning.
    static func spoken(_ new: VodPanSouFolderListing.FolderMessage?, after old: VodPanSouFolderListing.FolderMessage?) -> String? {
        guard let new, new.isWarning || new.offersReload || old == nil else { return nil }
        return new.text
    }

    @ViewBuilder private var remembered: some View {
        if let path = listing.remembered {
            let text = FL("现在存到：\(verbatim: path)")
            Text(verbatim: text).flayerFont(.roomCaption).foregroundStyle(FlayerPalette.textSecondary)
                .lineLimit(1).truncationMode(.middle).flayerFullText(text)
        }
    }

    private var place: some View {
        HStack(spacing: FlayerSpace.sm) {
            FlayerIconButton(symbol: "chevron.up", label: FL("回到上一级"), size: FlayerMetrics.rowButton,
                             isEnabled: !listing.isRoot && !listing.isCreating, action: actions.goUp)
            Text(verbatim: listing.location).flayerFont(.roomButton).foregroundStyle(FlayerPalette.textPrimary)
                .lineLimit(1).truncationMode(.middle).flayerFullText(listing.location)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.sm) {
            switch listing.reading {
            case .busy:
                busy(FL("正在载入…"))
                    .flayerLayoutProbe("vodPanSou.folderState")
                    .padding(FlayerSpace.sm)
                Spacer(minLength: 0)
            case .failed(let text):
                VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                    FlayerFormMessage(text: text)
                    VodPanSouPill(label: FL("重试"), action: actions.reload)
                }
                .flayerLayoutProbe("vodPanSou.folderState")
                .padding(FlayerSpace.sm)
                Spacer(minLength: 0)
            case .done:
                if let note = Self.emptyNote(listing) {
                    VodPanSouCaption(text: note)
                        .flayerLayoutProbe("vodPanSou.folderState")
                        .padding(FlayerSpace.sm)
                    Spacer(minLength: 0)
                } else {
                    folders
                    if let note = listing.skippedNote {
                        VodPanSouCaption(text: note)
                            .padding(.horizontal, FlayerSpace.sm)
                            .padding(.bottom, FlayerSpace.sm)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .frame(height: Self.listHeight(rows: rows, scale: textScale) + FlayerSpace.sm, alignment: .top)
        .disabled(listing.isCreating)
    }

    private var folders: some View {
        FlayerScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(listing.folders) { folder in
                    FlayerRow(title: folder.name, symbol: "folder", action: { actions.open(folder.id) }) {
                        Image(systemName: "chevron.right").flayerFont(.roomCaption)
                            .foregroundStyle(FlayerPalette.textTertiary).accessibilityHidden(true)
                    }
                    .help(folder.name)
                    .accessibilityHint(FL("打开这个文件夹"))
                    .flayerLayoutProbe("vodPanSou.folderRow.\(folder.id)")
                }
                if listing.isReadingMore {
                    busy(FL("正在载入…"))
                } else if listing.hasMore {
                    VodPanSouPill(label: FL("载入更多"), action: actions.readMore)
                }
            }
            .padding(FlayerSpace.sm)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .flayerLayoutProbe("vodPanSou.folderViewport")
    }

    private func busy(_ text: String) -> some View {
        HStack(spacing: FlayerSpace.sm) { VodBusySpinner().accessibilityHidden(true); VodPanSouCaption(text: text) }
    }

    private var newFolder: some View {
        HStack(spacing: FlayerSpace.sm) {
            FlayerField(placeholder: FL("新文件夹的名字"), text: Binding(get: { listing.newName }, set: actions.setName),
                        minHeight: FlayerMetrics.compactFieldHeight, isInvalid: listing.isNameInvalid, onSubmit: actions.create)
            if listing.isCreating { VodBusySpinner().accessibilityHidden(true) }
            VodPanSouPill(label: FL("新建"), isEnabled: listing.canCreate, action: actions.create)
        }
        .disabled(listing.isCreating)
    }

    /// Two lines are kept for it, so that a message does not move the buttons.
    private var messageArea: some View {
        ZStack(alignment: .topLeading) {
            FlayerFormMessage(text: "\n").hidden().accessibilityHidden(true)
            if let shown = listing.shown {
                HStack(spacing: FlayerSpace.sm) {
                    FlayerFormMessage(text: shown.text, tone: shown.isWarning ? .warning : .info)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if shown.offersReload { VodPanSouPill(label: FL("重新载入"), action: actions.reload) }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}
