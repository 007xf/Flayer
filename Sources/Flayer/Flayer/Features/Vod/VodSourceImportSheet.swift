import AppKit
import Foundation
import SwiftUI

/// What an import came to, for the result page of the import form.
struct VodImportSummary: Equatable {
    var added: Int
    /// `accepted.count - added`.
    var existing: Int
    /// How many of the accepted sources the adult filter hides at this moment.
    var hiddenAdult: Int
    var skipped: [VodSkippedLine]

    struct VodSkippedLine: Equatable {
        /// Index + 1.
        var ordinal: Int
        /// The safe configuration name the back end reports for a skipped site (`VodSkippedSite.displayName`, item D1); nil when it
        /// has none or an unsafe one, and the page then shows the ordinal only.
        var name: String?
        var reason: VodImportSkip
    }

    static func make(_ report: VodImportReport, isVisible: (VodSource) -> Bool) -> Self {
        .init(added: report.added, existing: max(report.accepted.count - report.added, 0),
              hiddenAdult: report.accepted.filter { !isVisible($0) }.count,
              skipped: report.skipped.map { .init(ordinal: $0.index + 1, name: $0.displayName, reason: $0.reason) })
    }
}

/// The sub-pages of the source manager: the same form changes page (in the main window) or opens as a sheet (in the settings window).
enum VodSourceSubpage: Identifiable, Equatable {
    case importConfig
    case importResult(VodImportSummary)
    case addFeed
    case sourceSettings(UUID)

    var id: String {
        switch self {
        case .importConfig: return "import"
        case .importResult: return "import-result"
        case .addFeed: return "add-feed"
        case .sourceSettings(let source): return "settings-\(source.uuidString)"
        }
    }
}

// MARK: - The sub-pages

/// The two ways a sub-page leaves: back to the list (the main window's sheet) or close (the settings window's sheet), and the swap of
/// the page itself (the import form gives way to its result).
struct VodSourceSubpageHost {
    var leave: () -> Void = {}
    var show: (VodSourceSubpage) -> Void = { _ in }
    /// A subscription was added (its id and how many sources it brought): the list says it under the new row.
    var feedAdded: (UUID, Int) -> Void = { _, _ in }
}

/// The page that `page` names, drawn in a `UtilityPanelPage`. The host sets the width and `subpageHeight`.
struct VodSourceSubpageView: View {
    let session: FlayerSession
    let page: VodSourceSubpage
    var fixture: VodSourceManagerFixture? = nil
    var host = VodSourceSubpageHost()

    var body: some View {
        switch page {
        case .importConfig: VodSourceImportLive(session: session, fixture: fixture, host: host)
        case .importResult(let summary): VodSourceImportResult(summary: summary, done: host.leave)
        case .addFeed: VodSourceFeedLive(session: session, fixture: fixture, host: host)
        case .sourceSettings(let source): VodSourceSettingsLive(session: session, sourceID: source, fixture: fixture, host: host)
        }
    }
}

/// The settings window's form of a sub-page: the same view in a sheet of the width of the manager's.
struct VodSourceSubpageSheet: View {
    let session: FlayerSession
    let page: VodSourceSubpage
    var fixture: VodSourceManagerFixture? = nil
    var host = VodSourceSubpageHost()

    var body: some View {
        VodSourceSubpageView(session: session, page: page, fixture: fixture, host: host)
            .frame(width: FlayerMetrics.vodSourceSheetWidth, height: VodSourceManagerRules.subpageHeight(page))
            .modifier(VodSourceSheetGround())
    }
}

/// The ground of a panel that is a sheet: the current film out of focus, dark whatever the system's appearance is.
struct VodSourceSheetGround: ViewModifier {
    func body(content: Content) -> some View {
        content.modifier(FlayerDialogGround(surroundings: .any)).preferredColorScheme(.dark)
    }
}

/// 只给影视源面板加分隔线；其他工具面板保留自己的底栏。
struct VodSourcePanelPage<Content: View, Footer: View>: View {
    let title: String
    let isBusy: Bool
    let status: String?
    @ViewBuilder let form: () -> Content
    @ViewBuilder let footer: () -> Footer
    @StateObject private var moreBelow = FlayerLocal(false)
    @Environment(\.flayerReduceMotion) private var reduceMotion

    init(title: String, isBusy: Bool = false, status: String? = nil,
         @ViewBuilder form: @escaping () -> Content, @ViewBuilder footer: @escaping () -> Footer) {
        self.title = title
        self.isBusy = isBusy
        self.status = status
        self.form = form
        self.footer = footer
    }

    var body: some View {
        UtilityPanelPage(title: title, isBusy: isBusy, status: status, inRoom: true, form: form) {
            footer()
                .overlay(alignment: .top) {
                    ZStack(alignment: .top) {
                        if moreBelow.value {
                            Rectangle().fill(FlayerPalette.hairline).transition(.opacity)
                        }
                    }
                    .frame(height: moreBelow.value ? FlayerMetrics.hairlineWidth : 0)
                    .flayerLayoutProbe("vod.source.footer.hairline")
                    .accessibilityHidden(true).allowsHitTesting(false)
                }
                .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: moreBelow.value)
        }
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentOffset.y + geometry.containerSize.height < geometry.contentSize.height + geometry.contentInsets.bottom - FlayerMetrics.hairlineWidth
        } action: { _, more in
            moreBelow.value = more
        }
    }
}

/// The buttons of a sub-page, at the trailing edge under the form.
struct VodSourceSubpageFooter<Buttons: View>: View {
    @ViewBuilder let buttons: () -> Buttons

    var body: some View {
        HStack(spacing: FlayerSpace.sm) {
            Spacer(minLength: 0)
            buttons()
        }
        .flayerLayoutProbe("vod.source.footer.buttons")
        .padding(.horizontal, RoomMetrics.toolInset)
        .padding(.top, FlayerSpace.md).padding(.bottom, RoomMetrics.toolFooterBottom)
    }
}

// MARK: - S3 the import form

/// What the import form holds: the way, the two inputs, whether the address has been left, and the state of the request.
struct VodImportDraft: Equatable {
    enum Mode: Hashable { case address, json }

    var mode = Mode.address
    var address = ""
    var json = ""
    /// The address field lost the focus or 导入 was pressed: only now a wrong address is called wrong.
    var addressVisited = false
    var isBusy = false
    /// What the last try said (spec 5.6); the status line of the page.
    var error: String? = nil

    static let empty = VodImportDraft()
}

struct VodSourceImportActions {
    var importNow: () -> Void = {}
    /// 取消: stops a running request and stays; leaves the page otherwise.
    var cancel: () -> Void = {}
    var chooseFile: () -> Void = {}
    var drop: ([NSItemProvider]) -> Bool = { _ in false }
}

/// S3: the form that reads a TVBox configuration from an address, from pasted text or from a file.
struct VodSourceImportForm: View {
    @Binding var draft: VodImportDraft
    var feedsOffered = false
    var actions = VodSourceImportActions()

    private enum Field: Hashable { case address, json }

    @FocusState private var focus: Field?

    private var field: Field { draft.mode == .address ? .address : .json }

    var body: some View {
        VodSourcePanelPage(title: VodSourceManagerRules.importPageTitle, isBusy: draft.isBusy,
                         status: draft.isBusy ? VodSourceManagerRules.importBusyStatus : nil) {
            Section {
                SettingsChoiceRow(label: FL("导入方式"), selection: $draft.mode, items: [(.address, FL("配置地址")), (.json, FL("粘贴 JSON"))]) {
                    Text(FL("导入方式"))
                }
                .disabled(draft.isBusy)
                if draft.mode == .address, draft.isBusy {
                    // While the address is read it is shown as it was sent, not as a dimmed field.
                    LabeledContent(FL("配置地址")) {
                        Text(verbatim: draft.address)
                            .flayerFont(.rowLabel)
                            .foregroundStyle(FlayerPalette.textPrimary)
                            .lineLimit(1).truncationMode(.middle)
                            .flayerFullText(draft.address)
                    }
                } else if draft.mode == .address {
                    let label = FL("配置地址")
                    let invalid = VodSourceManagerRules.importAddressIsInvalid(draft)
                    VodSourceNetworkFieldLayout(column: [(label, Self.addressPrompt)])
                        .row(label, invalid: invalid, warning: invalid ? VodSourceManagerRules.importAddressNote(draft, feedsOffered: feedsOffered) : nil) {
                            TextField(label, text: $draft.address, prompt: Text(verbatim: Self.addressPrompt))
                                .focused($focus, equals: .address)
                                .onSubmit { if !FlayerInputOwnership.composingForCurrentEvent { actions.importNow() } }
                                .disabled(draft.isBusy)
                        }
                } else {
                    SettingsFieldRow(label: FL("JSON"), text: $draft.json, prompt: FL("把配置文件的内容粘贴到这里"), lines: 6...12, outlined: true)
                        .focused($focus, equals: .json)
                        .disabled(draft.isBusy)
                }
                if draft.mode == .address, !VodSourceManagerRules.importAddressIsInvalid(draft) {
                    SettingsNote(text: VodSourceManagerRules.importAddressNote(draft, feedsOffered: feedsOffered))
                }
            }

            Section {
                LabeledContent {
                    SettingsButton(FL("从文件导入…"), action: actions.chooseFile).disabled(draft.isBusy).fixedSize()
                } label: {
                    EmptyView()
                }
                SettingsNote(text: VodSourceManagerRules.importFileNote)
            }
            if !draft.isBusy, let error = draft.error {
                Section {} footer: {
                    FlayerInlineNotice(text: error, status: .error)
                }
            }
        } footer: {
            VodSourceSubpageFooter {
                SettingsButton(FL("取消"), isCancel: true, action: actions.cancel)
                SettingsButton(draft.isBusy ? FL("正在导入…") : FL("导入", context: "button"), prominent: true, isDefault: true, action: actions.importNow)
                    .disabled(!VodSourceManagerRules.canImport(draft))
            }
        }
        .background {
            // ⌘Return sends the pasted text; Return belongs to the text field there.
            if draft.mode == .json {
                Button(action: actions.importNow) { EmptyView() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
            }
        }
        .autocorrectionDisabled()
        .onDrop(of: [.json], isTargeted: nil, perform: actions.drop)
        .onAppear { focusField() }
        .onChange(of: draft.mode) { focusField() }
        // The field comes back when the request ends or is cancelled (it is a plain row while the address is read).
        .onChange(of: draft.isBusy) { if !draft.isBusy { focusField() } }
        // A refusal gives the focus back to the field it came from.
        .onChange(of: draft.error) { if draft.error != nil { focusField() } }
        .onChange(of: focus) { old, new in
            // The address is "visited" when the focus leaves it; a wrong address is called wrong only from then on.
            if old == .address, new != .address, !draft.address.isEmpty { draft.addressVisited = true }
        }
    }

    private static let addressPrompt = "https://example.invalid/tvbox.json"

    private func focusField() {
        // The form has been laid out by the next turn of the run loop when the page has just appeared.
        DispatchQueue.main.async { focus = field }
    }
}

/// What reading a file may give: the data, or the back end's own refusal for a file that is too large or cannot be read.
@MainActor
enum VodSourceImportFiles {
    nonisolated static func read(_ url: URL) -> Result<Data, VodSupplyError> {
        if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size > VodTVBoxImport.byteLimit { return .failure(.tooLarge) }
        guard let data = try? Data(contentsOf: url) else { return .failure(.invalidConfig) }
        return data.count > VodTVBoxImport.byteLimit ? .failure(.tooLarge) : .success(data)
    }

    /// Whether a dropped file is one the page takes: a `.json` file (the drag of anything else is not accepted).
    static func accepts(_ url: URL) -> Bool { url.pathExtension.lowercased() == "json" }
}

/// S3 with its calls: reads the store, keeps the draft and the running request, and hands the result to the host.
struct VodSourceImportLive: View {
    let session: FlayerSession
    var fixture: VodSourceManagerFixture? = nil
    var host = VodSourceSubpageHost()

    @StateObject private var draft = FlayerLocal(VodImportDraft.empty)
    @StateObject private var request = FlayerLocal<Task<Void, Never>?>(nil)
    /// Counts the address requests; cancelling counts one more, so only the answer of the latest request is shown.
    @StateObject private var requestGeneration = FlayerLocal(0)
    @StateObject private var window = FlayerDialogWindowHolder()

    var body: some View {
        VodSourceImportForm(draft: Binding(get: { fixture?.importDraft ?? draft.value }, set: { if fixture == nil { draft.value = $0 } }),
                            feedsOffered: fixture?.resolvedFeatures.feeds ?? VodSourceManagerFeatures.make(session.vod.preferencesProvider().value).feeds,
                            actions: fixture == nil ? actions : VodSourceImportActions())
            .background(FlayerDialogWindowReader(holder: window))
            // The page going away (the switch was turned off, or the user left) takes the running request with it.
            .onDisappear {
                requestGeneration.value += 1
                request.value?.cancel()
                request.value = nil
            }
    }

    private var actions: VodSourceImportActions {
        var actions = VodSourceImportActions()
        actions.importNow = start
        actions.cancel = cancel
        actions.chooseFile = chooseFile
        actions.drop = drop
        return actions
    }

    private func start() {
        draft.value.addressVisited = true
        guard VodSourceManagerRules.canImport(draft.value) else { return }
        let store = session.vod
        draft.value.error = nil
        switch draft.value.mode {
        case .json:
            finish(Result { try store.importSourceJSON(Data(draft.value.json.utf8)) }, store: store, generation: nil)
        case .address:
            guard case .valid(let url) = VodSourceManagerRules.importAddressCheck(draft.value.address) else { return }
            requestGeneration.value += 1
            let generation = requestGeneration.value
            draft.value.isBusy = true
            request.value = Task { @MainActor in
                let result: Result<VodImportReport, Error>
                do { result = .success(try await store.importSourceList(at: url.absoluteString)) } catch { result = .failure(error) }
                finish(result, store: store, generation: generation)
            }
        }
    }

    private func cancel() {
        guard draft.value.isBusy else { host.leave(); return }
        requestGeneration.value += 1
        request.value?.cancel()
        request.value = nil
        draft.value.isBusy = false
    }

    /// `generation` is the address request the answer belongs to; a file or pasted text has none and is always shown.
    private func finish(_ result: Result<VodImportReport, Error>, store: VodStore, generation: Int?) {
        // An answer that comes after the user cancelled is not shown.
        guard VodSourceManagerRules.importAnswerIsShown(generation: generation, current: requestGeneration.value) else { return }
        draft.value.isBusy = false
        request.value = nil
        switch result {
        case .success(let report):
            host.show(.importResult(VodImportSummary.make(report, isVisible: store.sourceVisible)))
        case .failure(let error):
            draft.value.error = VodSourceManagerRules.supplyErrorText(error, context: .importConfig)
        }
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json, .plainText]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        let generation = requestGeneration.value
        FlayerDialog.present(panel, from: window.window) { response in
            if response == .OK, let url = panel.url { importRead(VodSourceImportFiles.read(url), generation: generation) }
        }
    }

    /// Takes a dropped `.json` file: the file is read inside the callback (the system removes the copy it hands over afterwards).
    private func drop(_ providers: [NSItemProvider]) -> Bool {
        guard !draft.value.isBusy,
              let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier("public.json") }) else { return false }
        let generation = requestGeneration.value
        provider.loadFileRepresentation(forTypeIdentifier: "public.json") { url, _ in
            let result: Result<Data, VodSupplyError> = url.map { VodSourceImportFiles.read($0) } ?? .failure(.invalidConfig)
            Task { @MainActor in importRead(result, generation: generation) }
        }
        return true
    }

    private func importRead(_ result: Result<Data, VodSupplyError>, generation: Int?) {
        guard VodSourceManagerRules.importAnswerIsShown(generation: generation, current: requestGeneration.value),
              !draft.value.isBusy else { return }
        let store = session.vod
        draft.value.error = nil
        switch result {
        case .failure(let error): draft.value.error = VodSourceManagerRules.supplyErrorText(error, context: .importConfig)
        case .success(let data): finish(Result { try store.importSourceJSON(data) }, store: store, generation: generation)
        }
    }
}

// MARK: - S4 the result

/// S4: what an import or a refresh came to.
struct VodSourceImportResult: View {
    let summary: VodImportSummary
    let done: () -> Void

    var body: some View {
        VodSourcePanelPage(title: VodSourceManagerRules.importResultTitle) {
            Section {
                notice
                ForEach(Array(VodSourceManagerRules.importSummaryNotes(summary).enumerated()), id: \.offset) { _, note in SettingsNote(text: note) }
            }
            if !summary.skipped.isEmpty {
                Section(VodSourceManagerRules.skippedSitesTitle) {
                    ForEach(VodSourceManagerRules.orderedSkips(summary), id: \.ordinal) { line in
                        LabeledContent {
                            Text(verbatim: VodSourceManagerRules.skipText(line.reason))
                                .flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
                                .multilineTextAlignment(.trailing)
                        } label: {
                            Text(verbatim: VodSourceManagerRules.skippedLabel(line)).flayerFont(.rowLabel).foregroundStyle(FlayerPalette.textPrimary)
                                .lineLimit(1).truncationMode(.tail)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        } footer: {
            VodSourceSubpageFooter {
                // Return and Esc both are 完成.
                SettingsButton(FL("完成"), prominent: true, isDefault: true, action: done)
                    .background { Button(action: done) { EmptyView() }.keyboardShortcut(.cancelAction).opacity(0).frame(width: 0, height: 0).accessibilityHidden(true) }
            }
        }
        .onAppear {
            AccessibilityNotification.Announcement(VodSourceManagerRules.importSummarySpoken(summary)).post()
        }
    }

    private var notice: some View {
        let tint: Color = {
            switch VodSourceManagerRules.importSummaryTone(summary) {
            case .success: return FlayerPalette.success
            case .info: return FlayerPalette.Surface.textSecondary
            case .warning: return FlayerPalette.warning
            }
        }()
        return FlayerStatusNotice(symbol: VodSourceManagerRules.importSummarySymbol(summary), tint: tint,
                                  text: VodSourceManagerRules.importSummaryText(summary))
    }
}
