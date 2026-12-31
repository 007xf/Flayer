import AppKit
import SwiftUI

/// The two tabs of the sources form.
enum CinemaSourcesTab: Equatable {
    case sources, removed
}

/// The form's two pages: the list, and the question before a source goes.
enum CinemaSourcesPage: Equatable {
    case list
    case confirmRemove(CinemaSource)
}

/// One row of 已移除的影片: every excluded file of one title, merged.
struct CinemaExcludedGroup: Identifiable, Equatable {
    var id: String
    var title: String
    var category: CinemaMediaCategory?
    var entryIDs: [String]
    var sourceName: String
    var addedAt: Date
}

/// What the sources form decides without a view (spec 3).
enum CinemaSourcesRules {
    static func symbol(kind: CinemaSourceKind, online: Bool) -> String {
        switch kind {
        case .localFolder: "folder"
        case .removableVolume: online ? "externaldrive" : "externaldrive.badge.xmark"
        case .webDAV: "network"
        case .quarkFS, .oneDrive, .googleDrive: "cloud"
        case .mountedShare: "server.rack"
        }
    }

    static func kindAndCount(_ source: CinemaSource, summary: CinemaSourceScanSummary?, titleCount: Int) -> String {
        let count = summary?.entryCount ?? titleCount
        return FL("\(verbatim: source.kind.displayName) · \(count) 部")
    }

    /// 类型 · n 部 [· 上次扫描 …], or after a scan that missed something its short sentence · 类型 · n 部, or with another error of the last scan
    /// 上次扫描出错：… · 类型 · n 部. `summary` is nil before a scan has told;
    /// the count then comes from the titles that have a copy in the source. A scan time of nil is not written (it is only kept in
    /// memory, so a restart empties it).
    static func subtitle(_ source: CinemaSource, summary: CinemaSourceScanSummary?, report: CinemaScanReport? = nil, titleCount: Int, now: Date = Date()) -> String {
        let lead = kindAndCount(source, summary: summary, titleCount: titleCount)
        if let report { return report.shortMessage + " · " + lead }
        if let error = summary?.lastError, !error.isEmpty { return FL("上次扫描出错：\(verbatim: error)") + " · " + lead }
        guard let scanned = summary?.lastScannedAt ?? source.lastScannedAt else { return lead }
        return lead + " · " + FL("上次扫描 \(verbatim: relativeTime(scanned, now: now))")
    }

    /// The VoiceOver value of a connected row: 部数 and, when it is known, the last scan (spec 3.8); what that scan missed comes first.
    static func spokenValue(_ source: CinemaSource, summary: CinemaSourceScanSummary?, report: CinemaScanReport? = nil, titleCount: Int, now: Date = Date()) -> String {
        let count = summary?.entryCount ?? titleCount
        if let report { return report.shortMessage + " · " + FL("\(count) 部") }
        guard let scanned = summary?.lastScannedAt ?? source.lastScannedAt else { return FL("\(count) 部") }
        return FL("\(count) 部，上次扫描 \(verbatim: relativeTime(scanned, now: now))")
    }

    /// The names of the sources whose scan has ended between two states (the form announces each: 「%@ 扫描完成」).
    static func finishedScans(old: Set<String>, new: Set<String>, sources: [CinemaSource]) -> [String] {
        sources.filter { old.contains($0.id) && !new.contains($0.id) }.map(\.name)
    }

    static func hasScanError(_ summary: CinemaSourceScanSummary?) -> Bool { !(summary?.lastError ?? "").isEmpty }

    static func relativeTime(_ date: Date, now: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = FlayerL10n.locale
        formatter.unitsStyle = .full
        return formatter.localizedString(for: date, relativeTo: now)
    }

    /// How many titles of the catalogue have a copy in each source (the number before a scan has reported its own).
    static func titleCounts(_ titles: [CinemaTitle]) -> [String: Int] {
        var counts: [String: Int] = [:]
        for title in titles {
            for id in Set(title.entries.compactMap(\.sourceID)) { counts[id, default: 0] += 1 }
        }
        return counts
    }

    /// 已移除的影片: one row per title (a series of 100 files is one row). The key is the entry's identity, else its name and year;
    /// the newest first.
    static func groupExcluded(_ entries: [CinemaEntry], sources: [CinemaSource]) -> [CinemaExcludedGroup] {
        var order: [String] = []
        var groups: [String: CinemaExcludedGroup] = [:]
        for entry in entries {
            let key = entry.identityKey.flatMap { $0.isEmpty ? nil : $0 } ?? "\(entry.title)|\(entry.year.map(String.init) ?? "")"
            if var group = groups[key] {
                group.entryIDs.append(entry.id)
                group.addedAt = max(group.addedAt, entry.addedAt)
                groups[key] = group
            } else {
                order.append(key)
                let source = sources.first { $0.id == entry.sourceID }?.name ?? ""
                groups[key] = CinemaExcludedGroup(id: key, title: entry.title, category: entry.category, entryIDs: [entry.id], sourceName: source,
                                                  addedAt: entry.addedAt)
            }
        }
        return order.compactMap { groups[$0] }.sorted { $0.addedAt != $1.addedAt ? $0.addedAt > $1.addedAt : $0.title < $1.title }
    }

    /// 类别 · n 个文件 · 来源 (the category is left out when unknown).
    static func excludedSubtitle(_ group: CinemaExcludedGroup) -> String {
        FL("\(verbatim: group.category?.displayName ?? "") · \(group.entryIDs.count) 个文件 · \(verbatim: group.sourceName)")
    }

    /// The backend lists at most this many excluded files.
    static let excludedLimit = 4096
    static func isTruncated(_ entries: [CinemaEntry]) -> Bool { entries.count >= excludedLimit }

    /// 已移除的影片 (n), or only 已移除的影片 when there is none.
    static func removedTabTitle(groupCount: Int) -> String { groupCount > 0 ? FL("已移除的影片 (\(groupCount))") : FL("已移除的影片") }

    // MARK: Row menu

    struct RowMenu: Equatable {
        var scanTitle: String
        var showsOrganize: Bool
        var removeTitle: String
    }

    /// 扫描 (停止扫描 while it runs), 整理文件… (the organizer switch is on and the source is a local folder that is there), 移除来源….
    static func rowMenu(for source: CinemaSource, isScanning: Bool, organizerOn: Bool) -> RowMenu {
        RowMenu(scanTitle: isScanning ? FL("停止扫描") : FL("扫描"), showsOrganize: organizerOn && source.kind == .localFolder && source.isOnline,
                removeTitle: FL("移除来源…"))
    }

    // MARK: Adding a drive

    enum DriveAdd: Equatable {
        /// A drive Flayer is connected to: one root source.
        case remote
        /// A mounted share is a folder of the machine.
        case mountedFolder
    }

    static func driveAdd(_ drive: CinemaConnectableDrive) -> DriveAdd { drive.kind.isRemote ? .remote : .mountedFolder }

    /// Adds a drive of the 添加网盘 menu: a connected drive as one root source, a mounted share as a folder of the machine.
    @MainActor static func add(_ drive: CinemaConnectableDrive, to cinema: CinemaService) async throws {
        switch driveAdd(drive) {
        case .remote: _ = try await cinema.addRemoteDriveSource(driveID: drive.id, kind: drive.kind, name: drive.displayName)
        case .mountedFolder: _ = try await cinema.addLocalOrUSBFolder(drive.rootURL, customName: drive.displayName)
        }
    }

    /// 名称（类型）, or 名称（已添加） for a drive that is a source already (the item is disabled and checked).
    static func driveTitle(_ drive: CinemaConnectableDrive) -> String {
        drive.isAlreadyAdded ? FL("\(verbatim: drive.displayName)（已添加）") : FL("\(verbatim: drive.displayName)（\(verbatim: drive.kind.displayName)）")
    }

    // MARK: Keys

    enum Key: Equatable { case `return`, escape, delete }
    enum KeyOutcome: Equatable { case done, cancelRemove, confirmRemove, askRemove, nothing }

    /// What a key does in the form: Return and Esc close the list; on the question Return and Esc both say no; Delete on a row asks
    /// before it removes.
    static func keyOutcome(_ key: Key, page: CinemaSourcesPage, hasFocusedRow: Bool) -> KeyOutcome {
        switch (page, key) {
        case (.list, .return), (.list, .escape): .done
        case (.list, .delete): hasFocusedRow ? .askRemove : .nothing
        case (.confirmRemove, .return), (.confirmRemove, .escape): .cancelRemove
        case (.confirmRemove, .delete): .nothing
        }
    }
}

// MARK: - More rules

extension CinemaSourcesRules {
    /// The height of the list area: as tall as its rows, never under 240 pt or over 360 pt (the rest scrolls).
    static func listHeight(rowCount: Int) -> CGFloat {
        let content = CGFloat(rowCount) * (FlayerMetrics.rowHeightTwoLines + FlayerSpace.xxs) + FlayerSpace.xs
        return min(max(content, FlayerMetrics.cinemaSourcesListMinHeight), FlayerMetrics.cinemaSourcesListMaxHeight)
    }

    enum Failure: Equatable { case add, remove, restore }

    /// 无法添加这个来源：…, 无法移除这个来源：…, 无法恢复：….
    static func failureText(_ failure: Failure, error: Error) -> String {
        let reason = error.localizedDescription
        switch failure {
        case .add: return FL("无法添加这个来源：\(verbatim: reason)")
        case .remove: return FL("无法移除这个来源：\(verbatim: reason)")
        case .restore: return FL("无法恢复：\(verbatim: reason)")
        }
    }

    /// The name of a connectable drive's menu item is checked while the drive is a source already.
    static func isDriveItemEnabled(_ drive: CinemaConnectableDrive) -> Bool { !drive.isAlreadyAdded }

    /// The label of the whole-list scan button.
    static func scanAllTitle(isScanningAll: Bool) -> String { isScanningAll ? FL("停止全部扫描") : FL("全部扫描") }

    /// The VoiceOver value of a row: 部数 and last scan, or not connected, or scanning.
    static func rowValue(_ row: CinemaSourceRowModel) -> String {
        let status: String
        if row.isScanning { status = FL("正在扫描…") }
        else if !row.source.isOnline { status = FL("未连接") }
        else { return row.spoken ?? row.subtitle }
        return row.hasError ? status + " · " + row.subtitle : status
    }
}

// MARK: - Data

/// One row of the list of sources, as the form draws it.
struct CinemaSourceRowModel: Identifiable, Equatable {
    var source: CinemaSource
    var subtitle: String
    var symbol: String
    var isScanning: Bool
    var hasError: Bool
    var menu: CinemaSourcesRules.RowMenu
    /// The spoken value of the row (nil: the subtitle is read).
    var spoken: String? = nil
    /// While a fresh scan runs, draw only the kind and count; help and VoiceOver retain the full prior diagnostic.
    var scanningSubtitle: String? = nil
    var id: String { source.id }
    var displayedSubtitle: String { scanningSubtitle ?? subtitle }
    var helpText: String { subtitle }
    var accessibilityValue: String { CinemaSourcesRules.rowValue(self) }
}

/// Everything the form draws (spec 3.6).
struct CinemaSourcesData {
    var page: CinemaSourcesPage = .list
    var tab: CinemaSourcesTab = .sources
    /// The first load has ended (before it the list is a skeleton).
    var isLoaded = true
    var rows: [CinemaSourceRowModel] = []
    var excludedGroups: [CinemaExcludedGroup] = []
    var excludedTruncated = false
    var drives: [CinemaConnectableDrive] = []
    var isScanningAll = false
    var isAdding = false
    var error: String?
    var organizerOn = false

    var removedTitle: String { CinemaSourcesRules.removedTabTitle(groupCount: excludedGroups.count) }

    static func make(sources: [CinemaSource], summaries: [String: CinemaSourceScanSummary], reports: [String: CinemaScanReport] = [:], titles: [CinemaTitle], scanning: Set<String>,
                     excluded: [CinemaEntry], drives: [CinemaConnectableDrive], organizerOn: Bool, isLoaded: Bool, page: CinemaSourcesPage,
                     tab: CinemaSourcesTab, isAdding: Bool, error: String?, now: Date = Date()) -> CinemaSourcesData {
        let counts = CinemaSourcesRules.titleCounts(titles)
        let rows = sources.map { source in
            let summary = summaries[source.id], report = reports[source.id], count = counts[source.id] ?? 0
            let isScanning = scanning.contains(source.id), hasError = report != nil || CinemaSourcesRules.hasScanError(summary)
            return CinemaSourceRowModel(
                source: source,
                subtitle: CinemaSourcesRules.subtitle(source, summary: summary, report: report, titleCount: count, now: now),
                symbol: CinemaSourcesRules.symbol(kind: source.kind, online: source.isOnline), isScanning: isScanning,
                hasError: hasError,
                menu: CinemaSourcesRules.rowMenu(for: source, isScanning: isScanning, organizerOn: organizerOn),
                spoken: hasError && report == nil ? nil : CinemaSourcesRules.spokenValue(source, summary: summary, report: report, titleCount: count, now: now),
                scanningSubtitle: isScanning ? CinemaSourcesRules.kindAndCount(source, summary: summary, titleCount: count) : nil)
        }
        return CinemaSourcesData(page: page, tab: tab, isLoaded: isLoaded, rows: rows,
                                 excludedGroups: CinemaSourcesRules.groupExcluded(excluded, sources: sources),
                                 excludedTruncated: CinemaSourcesRules.isTruncated(excluded), drives: drives, isScanningAll: !scanning.isEmpty,
                                 isAdding: isAdding, error: error, organizerOn: organizerOn)
    }
}

/// What the form's controls do; each does nothing until the live form sets it.
struct CinemaSourcesActions {
    var addFolder: () -> Void = {}
    var addDrive: (CinemaConnectableDrive) -> Void = { _ in }
    var openDriveBrowser: () -> Void = {}
    var refreshDrives: () -> Void = {}
    var scan: (CinemaSource) -> Void = { _ in }
    var stopScan: (CinemaSource) -> Void = { _ in }
    var scanAll: () -> Void = {}
    var stopAll: () -> Void = {}
    var askRemove: (CinemaSource) -> Void = { _ in }
    var confirmRemove: (CinemaSource) -> Void = { _ in }
    var cancelRemove: () -> Void = {}
    var restore: (CinemaExcludedGroup) -> Void = { _ in }
    var restoreAll: () -> Void = {}
    var organize: (CinemaSource) -> Void = { _ in }
    var selectTab: (CinemaSourcesTab) -> Void = { _ in }
    var dismissError: () -> Void = {}
    var done: () -> Void = {}
}

// MARK: - Adding a folder

/// The folder panel, shared by the form's 添加文件夹… and the page's empty state.
@MainActor enum CinemaSourcesFlow {
    /// The panel: one folder, nothing else.
    static func makePanel() -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = FL("添加")
        panel.message = FL("选择一个包含影片的文件夹。")
        return panel
    }

    /// Asks for a folder and adds it (the service scans it at once). `window` is the window the panel hangs from: the form's own, or
    /// the main window. A failure goes to `report` (the form's notice; the page shows it as a message).
    static func addFolder(session: FlayerSession, window: NSWindow?, started: @escaping () -> Void = {}, finished: @escaping () -> Void = {},
                          report: ((String) -> Void)? = nil) {
        guard session.cinemaOn else { return }
        let panel = makePanel()
        FlayerDialog.present(panel, from: window) { response in
            guard response == .OK, let url = panel.url else { return }
            started()
            Task {
                do { _ = try await session.cinema.addLocalOrUSBFolder(url) } catch {
                    let text = CinemaSourcesRules.failureText(.add, error: error)
                    if let report { report(text) } else { session.ui.showOSD(text) }
                }
                finished()
            }
        }
    }
}

// MARK: - The form (live)

/// The form of 管理来源: reads the service, owns the page and tab, and wires the actions. The two pages (list, question) are the same
/// form: nothing is layered on it.
struct CinemaSourcesDialog: View {
    let session: FlayerSession
    var initialTab: CinemaSourcesTab = .sources
    let finish: () -> Void

    @StateObject private var page = FlayerLocal(CinemaSourcesPage.list)
    @StateObject private var tab: FlayerLocal<CinemaSourcesTab>
    @StateObject private var error = FlayerLocal<String?>(nil)
    @StateObject private var isAdding = FlayerLocal(false)
    @StateObject private var skeletonShown = FlayerLocal(false)
    @StateObject private var host = FlayerDialogWindowHolder()

    init(session: FlayerSession, initialTab: CinemaSourcesTab = .sources, finish: @escaping () -> Void) {
        self.session = session
        self.initialTab = initialTab
        self.finish = finish
        _tab = StateObject(wrappedValue: FlayerLocal(initialTab))
    }

    var body: some View {
        // The cinema was switched off while the form was open: it ends.
        if session.cinemaOn {
            content(session.cinema)
        } else {
            Color.clear.frame(width: 1, height: 1).onAppear { finish() }
        }
    }

    func data(_ cinema: CinemaService) -> CinemaSourcesData {
        let loaded = CinemaPageRules.isLoaded(hasLoadedOnce: session.cinemaPage.hasLoadedOnce, isLoading: cinema.isLoading, lastError: cinema.pageError)
        return CinemaSourcesData.make(sources: cinema.sources, summaries: cinema.scanSummaries, reports: cinema.scanReports, titles: cinema.snapshot.allTitles,
                                      scanning: cinema.scanningSourceIDs, excluded: cinema.excludedEntries, drives: cinema.connectableDrives,
                                      organizerOn: session.organizerOn, isLoaded: loaded, page: page.value, tab: tab.value,
                                      isAdding: isAdding.value, error: error.value)
    }

    private func content(_ cinema: CinemaService) -> some View {
        let model = data(cinema)
        return CinemaSourcesDialogBody(data: model, skeletonShown: skeletonShown.value, actions: actions(cinema))
            .background(FlayerDialogWindowReader(holder: host))
            .onAppear {
                session.cinemaPage.dismissSources = finish
                cinema.start()
                cinema.refreshConnectableDrives()
            }
            .onDisappear { session.cinemaPageStorage?.dismissSources = nil }
            .onChange(of: cinema.scanningSourceIDs) { old, new in
                for name in CinemaSourcesRules.finishedScans(old: old, new: new, sources: cinema.sources) {
                    AccessibilityNotification.Announcement(FL("\(verbatim: name) 扫描完成")).post()
                }
            }
            .task(id: model.isLoaded) {
                guard !model.isLoaded else { skeletonShown.value = false; return }
                try? await Task.sleep(for: DriveListingPhase.skeletonDelay)
                if !Task.isCancelled { skeletonShown.value = true }
            }
            .modifier(CinemaDialogResizer(host: host, key: CinemaDialogResizer.Key(page: model.page, tab: model.tab, rows: model.rows.count,
                                                                                     removed: model.excludedGroups.count, hasError: model.error != nil)))
    }

    private func actions(_ cinema: CinemaService) -> CinemaSourcesActions {
        var a = CinemaSourcesActions()
        let fail: (CinemaSourcesRules.Failure, Error) -> Void = { failure, cause in error.value = CinemaSourcesRules.failureText(failure, error: cause) }
        a.addFolder = {
            CinemaSourcesFlow.addFolder(session: session, window: host.window, started: { isAdding.value = true; error.value = nil },
                                        finished: { isAdding.value = false }, report: { error.value = $0 })
        }
        a.addDrive = { drive in
            isAdding.value = true
            error.value = nil
            Task {
                do { try await CinemaSourcesRules.add(drive, to: cinema) } catch { fail(.add, error) }
                isAdding.value = false
            }
        }
        a.openDriveBrowser = { finish(); session.presentDriveBrowser() }
        a.refreshDrives = { cinema.refreshConnectableDrives() }
        a.scan = { source in Task { await cinema.scanSource(id: source.id) } }
        a.stopScan = { cinema.cancelScan(sourceID: $0.id) }
        a.scanAll = { Task { await cinema.scanAllSources() } }
        a.stopAll = { cinema.cancelScan(sourceID: nil) }
        a.askRemove = { page.value = .confirmRemove($0) }
        a.cancelRemove = { page.value = .list }
        a.confirmRemove = { source in
            Task {
                do { try await cinema.removeSource(id: source.id) } catch { fail(.remove, error) }
                page.value = .list
            }
        }
        a.restore = { group in
            Task {
                do { for id in group.entryIDs { try await cinema.restoreExcluded(entryID: id) } } catch { fail(.restore, error) }
            }
        }
        a.restoreAll = { Task { do { try await cinema.restoreAllExcluded() } catch { fail(.restore, error) } } }
        a.organize = { source in
            finish()
            FileOrganizerDialog.present(session: session, source: source, window: session.window, startOn: .plan)
        }
        a.selectTab = { tab.value = $0 }
        a.dismissError = { error.value = nil }
        a.done = finish
        return a
    }
}

/// Fits the sheet to its content again when the form changes its page, tab or number of rows (the host sizes it once, when it opens).
struct CinemaDialogResizer: ViewModifier {
    struct Key: Equatable {
        var page: CinemaSourcesPage
        var tab: CinemaSourcesTab
        var rows: Int
        var removed: Int
        var hasError: Bool
    }

    let host: FlayerDialogWindowHolder
    let key: Key

    func body(content: Content) -> some View {
        content.onChange(of: key) {
            DispatchQueue.main.async {
                guard let window = host.window, let view = window.contentView else { return }
                let size = view.fittingSize
                if size.height > 0, abs(window.contentLayoutRect.height - size.height) > 0.5 { window.setContentSize(NSSize(width: window.contentLayoutRect.width, height: size.height)) }
            }
        }
    }
}

// MARK: - The form (body)

/// The form drawn from plain values: the list page (two tabs) and the question that follows 移除来源…. The live form and the render
/// fixtures both feed it.
struct CinemaSourcesDialogBody: View {
    let data: CinemaSourcesData
    var skeletonShown = true
    var actions: CinemaSourcesActions
    /// The row that shows its hover fill (the render fixture); nil: none.
    var selectedRowID: String?
    var rowMeasurement: CinemaMeasurement?

    @StateObject private var selectedRow = FlayerLocal<String?>(nil)
    @Environment(\.flayerFamily) private var family
    @Environment(\.flayerReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            switch data.page {
            case .list: listPage.transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
            case .confirmRemove(let source): confirmPage(source).transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
            }
        }
        .animation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion), value: data.page)
        .animation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion), value: data.tab)
    }

    // MARK: The question

    private func confirmPage(_ source: CinemaSource) -> some View {
        let prompt = CinemaAddRules.removalPrompt(name: source.name, isSource: true)
        return FlayerDialogFrame(title: prompt.title, symbol: prompt.symbol, message: prompt.message, confirmTitle: prompt.confirmTitle,
                                 isDestructive: true, onCancel: actions.cancelRemove, onConfirm: { actions.confirmRemove(source) }) { EmptyView() }
    }

    // MARK: The list page

    /// The sources come in after the form has opened: in a low window the page scrolls and its buttons stay.
    private var listPage: some View {
        RoomDialogKeepingButtons {
            listContent.padding([.horizontal, .top], FlayerSpace.xl)
        } buttons: {
            Group {
                switch data.tab {
                case .sources: sourceButtons
                case .removed: removedButtons
                }
            }
            // The content brings the space of its fade along, which is more than the gap between the two.
            .padding(.top, FlayerSpace.md - RoomMetrics.dialogListFade)
            .padding([.horizontal, .bottom], FlayerSpace.xl)
        }
        .background {
            // Esc closes the form; Return is the visible 完成.
            Button(FL("完成"), action: actions.done).keyboardShortcut(.cancelAction).opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
        }
    }

    private var listContent: some View {
        VStack(alignment: .leading, spacing: family == .room ? FlayerSpace.xl : FlayerSpace.lg) {
            header
            FlayerFittingSegmented(label: FL("管理来源"), selection: Binding(get: { data.tab }, set: { actions.selectTab($0) }),
                                   items: [FlayerSegmentItem(value: CinemaSourcesTab.sources, title: FL("来源", context: "cinema")),
                                           FlayerSegmentItem(value: CinemaSourcesTab.removed, title: data.removedTitle,
                                                             accessibilityLabel: FL("已移除的影片"))])
            if let error = data.error {
                FlayerInlineNotice(text: error, actions: [FlayerNoticeAction(title: FL("知道了"), action: actions.dismissError)], status: .error)
                    .flayerLayoutProbe("cinema.sources.addError")
                    .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
            }
            switch data.tab {
            case .sources: sourcesTab
            case .removed: removedTab
            }
        }
    }

    /// On the ground of the window the head is that of `RoomDialogFrame`; in a panel of its own the form keeps the icon block.
    @ViewBuilder private var header: some View {
        if family == .room {
            VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                Text(FL("管理来源")).flayerFont(.roomDialogTitle).foregroundStyle(FlayerPalette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
                Text(FL("扫描只读取来源里的文件，不会改动它们。")).flayerFont(.roomBody).lineSpacing(RoomMetrics.overviewLineSpacing)
                    .foregroundStyle(FlayerPalette.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
        } else {
            panelHeader
        }
    }

    private var buttonSize: FlayerPillButton.Size { family == .room ? .hero : .regular }

    private var panelHeader: some View {
        HStack(alignment: .top, spacing: FlayerSpace.md) {
            Image(systemName: "folder")
                .font(.flayerGlyph(FlayerMetrics.dialogIconGlyph, weight: .semibold))
                .foregroundStyle(FlayerPalette.mark)
                .frame(width: FlayerMetrics.actionIconTile, height: FlayerMetrics.actionIconTile)
                .background(RoundedRectangle(cornerRadius: FlayerRadius.iconTile, style: .continuous).fill(FlayerPalette.selectedFill))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                FlayerShortText(text: FL("管理来源"), style: .sectionTitle).foregroundStyle(FlayerPalette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
                FlayerDialogMessage(text: FL("扫描只读取来源里的文件，不会改动它们。"))
            }
            Spacer(minLength: 0)
        }
    }

    private var sourcesTab: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.md) {
            listArea(rowCount: data.rows.count) {
                if !data.isLoaded {
                    if skeletonShown { skeletonRows }
                } else if data.rows.isEmpty {
                    FlayerEmptyState(symbol: "folder.badge.plus", title: FL("还没有添加来源"),
                                     message: FL("用“添加文件夹…”加入本地文件夹、外接磁盘或挂载到本机的网盘目录，用“添加网盘”连接 Flayer 里已配置的网盘。"), scale: .small)
                } else {
                    ForEach(data.rows) { row in sourceRow(row) }
                }
            }
            if !data.rows.isEmpty {
                FlayerShortText(text: FL("本地文件夹、外接磁盘和挂载到本机的网盘目录（如 CloudDrive2）用“添加文件夹…”；Flayer 里已连接的网盘用“添加网盘”。"),
                                style: .cardCaption)
                    .foregroundStyle(FlayerPalette.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var skeletonRows: some View {
        ForEach(0..<3, id: \.self) { _ in
            RoundedRectangle(cornerRadius: FlayerRadius.control, style: .continuous).fill(FlayerPalette.quietFill)
                .frame(height: FlayerMetrics.rowHeightTwoLines)
        }
        .accessibilityHidden(true)
    }

    private func listArea<Rows: View>(rowCount: Int, @ViewBuilder rows: () -> Rows) -> some View {
        let content = rows()
        return FlayerScrollView {
            LazyVStack(alignment: .leading, spacing: FlayerSpace.xxs) { content }
                .padding(FlayerSpace.xxs)
        }
        .frame(height: CinemaSourcesRules.listHeight(rowCount: rowCount))
        .overlay { ListOutline() }
    }

    // MARK: Rows

    private func sourceRow(_ row: CinemaSourceRowModel) -> some View {
        let source = row.source
        let line = row.displayedSubtitle
        let highlightsError = row.hasError && !row.isScanning
        var subtitle = AttributedString(line)
        if highlightsError { subtitle.foregroundColor = FlayerPalette.warningText }
        // Siblings, not an overlay or a nested button. The text gets the remaining width, even at the largest type size.
        return HStack(spacing: FlayerSpace.xs) {
            FlayerRow(title: source.name, subtitle: line, symbol: row.symbol, isSelected: selectedRowID == row.id || selectedRow.value == row.id,
                      action: { selectedRow.value = row.id }) { EmptyView() }
                .secondarySubtitle()
                .attributedSubtitle(highlightsError ? subtitle : nil)
                .help(row.helpText)
                .cinemaMeasure("text", report: rowMeasurement)
                .onKeyPress(keys: KeyEquivalent.backspaces.union([.deleteForward]), phases: .down) { _ in
                    guard CinemaSourcesRules.keyOutcome(.delete, page: .list, hasFocusedRow: true) == .askRemove else { return .ignored }
                    actions.askRemove(source)
                    return .handled
                }
            HStack(spacing: FlayerSpace.sm) {
                if row.isScanning {
                    ProgressView().controlSize(.small)
                    Text(FL("正在扫描…")).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
                    FlayerPillButton(title: FL("停止"), style: .ghost, size: .compact) { actions.stopScan(source) }
                } else if !source.isOnline {
                    FlayerBadge(text: FL("未连接"), tone: .warning)
                }
                rowMenu(row)
            }
            .fixedSize()
            .cinemaMeasure("actions", report: rowMeasurement)
            .padding(.trailing, FlayerSpace.sm)
        }
        .cinemaMeasure("row", report: rowMeasurement)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(FL("\(verbatim: source.name)，\(verbatim: source.kind.displayName)"))
        .accessibilityValue(row.accessibilityValue)
    }

    private func rowMenu(_ row: CinemaSourceRowModel) -> some View {
        let source = row.source
        return Menu {
            Button(row.menu.scanTitle) { row.isScanning ? actions.stopScan(source) : actions.scan(source) }
            if row.menu.showsOrganize { Button(FL("整理文件…")) { actions.organize(source) } }
            Divider()
            Button(row.menu.removeTitle, role: .destructive) { actions.askRemove(source) }
        } label: {
            Image(systemName: "ellipsis")
                .font(.flayerGlyph(FlayerMetrics.rowButton * 0.46, weight: .semibold))
                .foregroundStyle(FlayerPalette.textPrimary)
                .frame(width: FlayerMetrics.rowButton, height: FlayerMetrics.rowButton)
                .contentShape(Circle())
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden)
        .fixedSize()
        .help(FL("更多"))
        .accessibilityLabel(FL("\(verbatim: source.name) 的更多操作"))
    }

    // MARK: The buttons

    private var sourceButtons: some View {
        let adding = data.isAdding
        let scanAllTitle = CinemaSourcesRules.scanAllTitle(isScanningAll: data.isScanningAll)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: FlayerSpace.sm) {
                addButtons(adding: adding)
                Spacer(minLength: FlayerSpace.sm)
                scanAndDone(title: scanAllTitle)
            }
            VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                HStack(spacing: FlayerSpace.sm) { addButtons(adding: adding) }
                HStack(spacing: FlayerSpace.sm) { Spacer(minLength: 0); scanAndDone(title: scanAllTitle) }
            }
        }
    }

    @ViewBuilder private func addButtons(adding: Bool) -> some View {
        FlayerPillButton(title: adding ? FL("正在添加…") : FL("添加文件夹…"), style: .secondary, size: buttonSize, isEnabled: !adding,
                         reservedTitles: [FL("添加文件夹…"), FL("正在添加…")], action: actions.addFolder)
        CinemaMenuPill(title: adding ? FL("正在添加…") : FL("添加网盘"), symbol: "externaldrive.connected.to.line.below", label: FL("添加网盘"), isRegular: true) {
            if data.drives.isEmpty {
                Button(FL("没有已连接的网盘")) {}.disabled(true)
            } else {
                ForEach(data.drives) { drive in
                    Button { actions.addDrive(drive) } label: {
                        if drive.isAlreadyAdded { Label(CinemaSourcesRules.driveTitle(drive), systemImage: "checkmark") } else { Text(CinemaSourcesRules.driveTitle(drive)) }
                    }
                    .disabled(!CinemaSourcesRules.isDriveItemEnabled(drive))
                }
            }
            Divider()
            Button(FL("打开 NAS 与媒体库…")) { actions.openDriveBrowser() }
        }
        .disabled(adding)
        .onHover { if $0 { actions.refreshDrives() } }
        .flayerLayoutProbe("cinema.sources.addDrive")
    }

    @ViewBuilder private func scanAndDone(title: String) -> some View {
        FlayerPillButton(title: title, style: .secondary, size: buttonSize, isEnabled: !data.rows.isEmpty, reservedTitles: [FL("全部扫描"), FL("停止全部扫描")]) {
            if data.isScanningAll { actions.stopAll() } else { actions.scanAll() }
        }
        FlayerPillButton(title: FL("完成"), style: .prominent, size: buttonSize, isDefault: true, action: actions.done)
    }

    private var removedButtons: some View {
        HStack(spacing: FlayerSpace.sm) {
            Spacer(minLength: 0)
            FlayerPillButton(title: FL("全部恢复"), style: .secondary, size: buttonSize, isEnabled: !data.excludedGroups.isEmpty, action: actions.restoreAll)
            FlayerPillButton(title: FL("完成"), style: .prominent, size: buttonSize, isDefault: true, action: actions.done)
        }
    }

    // MARK: The removed titles

    private var removedTab: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.md) {
            listArea(rowCount: data.excludedGroups.count) {
                if data.excludedGroups.isEmpty {
                    FlayerEmptyState(symbol: "archivebox", title: FL("没有已移除的影片"), message: FL("从影院移除的扫描影片会列在这里，可以随时恢复。"), scale: .small)
                } else {
                    ForEach(data.excludedGroups) { group in removedRow(group) }
                    if data.excludedTruncated {
                        Text(FL("只显示最近 4096 个文件。")).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
                            .padding(.horizontal, FlayerSpace.control).padding(.vertical, FlayerSpace.xs)
                    }
                }
            }
            FlayerShortText(text: FL("只列出扫描得到的影片。手动添加的影片移除后不会出现在这里，需要重新添加。"), style: .cardCaption)
                .foregroundStyle(FlayerPalette.textSecondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func removedRow(_ group: CinemaExcludedGroup) -> some View {
        ZStack(alignment: .trailing) {
            FlayerRow(title: group.title, subtitle: CinemaSourcesRules.excludedSubtitle(group), action: {}) { EmptyView() }
                .secondarySubtitle()
            FlayerPillButton(title: FL("恢复", context: "cinema"), style: .secondary, size: .compact) { actions.restore(group) }
                .accessibilityLabel(FL("恢复\(verbatim: group.title)"))
                .padding(.trailing, FlayerSpace.sm)
        }
        .accessibilityElement(children: .contain)
    }
}

/// The 1 pt edge of the list area under Increase Contrast.
private struct ListOutline: View {
    @Environment(\.flayerIncreaseContrast) private var increaseContrast

    var body: some View {
        if increaseContrast {
            RoundedRectangle(cornerRadius: FlayerRadius.control, style: .continuous).strokeBorder(FlayerPalette.hairlineStrong, lineWidth: 1).allowsHitTesting(false)
        }
    }
}
