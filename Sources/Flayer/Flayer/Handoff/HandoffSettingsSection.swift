import AppKit
import SwiftUI

/// What the section needs to know about this Mac. Live by default (it asks the system once when the page opens); the render samples
/// pass fixed values, so that no real application is read.
struct HandoffSettingsInputs: Equatable {
    /// The applications that take magnet links, best first (the cloud client is not among the downloader choices).
    var applications: [HandoffTarget]
    /// The cloud client's name when the cloud mode is available.
    var cloudApplicationName: String?
    /// Whether "automatic" currently means the cloud client.
    var automaticPrefersCloud: Bool

    @MainActor static func live(_ coordinator: HandoffCoordinator) -> HandoffSettingsInputs {
        HandoffSettingsInputs(applications: coordinator.magnetApplications(), cloudApplicationName: coordinator.cloudApplicationName,
                              automaticPrefersCloud: coordinator.automaticPrefersCloud)
    }

    var localApplications: [HandoffTarget] { applications.filter { $0.kind == .bitTorrentClient } }

    /// The mode the picker shows: "automatic" shows where hand-offs really go (a stored application wins under automatic, as in
    /// `HandoffTargets.preselected`, otherwise the language default); a stored choice shows itself.
    func shownMode(stored: HandoffMode, storedBundleID: String? = nil) -> HandoffMode {
        switch stored {
        case .automatic:
            if let storedBundleID, let application = applications.first(where: { $0.bundleIdentifier == storedBundleID }) {
                return application.kind == .cloudDrive ? .cloud : .local
            }
            return automaticPrefersCloud ? .cloud : .local
        case .cloud, .local: return stored
        }
    }

    /// The downloader the picker shows: "" is the system default (the first application), also for a stored application that is
    /// gone or is the first one anyway.
    func shownDownloader(storedBundleID: String?) -> String {
        let apps = localApplications
        guard let first = apps.first, let stored = storedBundleID,
              stored != first.bundleIdentifier, apps.contains(where: { $0.bundleIdentifier == stored }) else { return "" }
        return stored
    }

    /// Picking a downloader while the mode is (or, for "automatic", resolves to) the cloud client would have no effect: the mode
    /// follows the pick, so the picker and the hand-off agree.
    static func mode(afterPickingDownloader selection: String, current: HandoffMode, automaticPrefersCloud: Bool) -> HandoffMode {
        guard !selection.isEmpty else { return current }
        switch current {
        case .cloud: return .local
        case .automatic: return automaticPrefersCloud ? .local : .automatic
        case .local: return .local
        }
    }

    /// What is stored for a downloader picked in the picker: nothing for the system default.
    static func storedDownloader(forSelection selection: String) -> String? { selection.isEmpty ? nil : selection }
}

private struct HandoffSettingsInputsKey: EnvironmentKey {
    static let defaultValue: HandoffSettingsInputs? = nil
}

extension EnvironmentValues {
    /// What the hand-off settings group shows instead of asking this Mac (the render samples set it; nil in the app).
    var handoffSettingsInputs: HandoffSettingsInputs? {
        get { self[HandoffSettingsInputsKey.self] }
        set { self[HandoffSettingsInputsKey.self] = newValue }
    }
}

/// The "磁力链接与种子" group at the end of the library settings page: where magnet links and torrent files go, whether to ask first,
/// and the folder to watch for finished downloads.
struct HandoffSettingsSection: View {
    let session: FlayerSession
    /// Fixed answers for the render samples; nil reads this Mac when the section appears.
    @Environment(\.handoffSettingsInputs) private var fixedInputs

    @Bindable private var store = FlayerPreferencesStore.shared
    @StateObject private var loaded = FlayerLocal<HandoffSettingsInputs?>(nil)

    private var inputs: HandoffSettingsInputs? { fixedInputs ?? loaded.value }

    var body: some View {
        Section(FL("磁力链接与种子")) {
            if let inputs {
                if let cloudName = inputs.cloudApplicationName {
                    SettingsPickerRow(title: FL("转交方式"), selection: modeBinding(inputs), items: [
                        (HandoffMode.local, FL("本机下载软件")),
                        (HandoffMode.cloud, FL("网盘云下载（\(verbatim: cloudName)）")),
                    ])
                }
                downloaderRow(inputs)
            }
            Toggle(FL("转交前先确认"), isOn: Binding(get: { !store.value.handoffSkipConfirmation },
                                                set: { store.value.handoffSkipConfirmation = !$0 }))
            folderRow
            let ready = Self.canRemind(folderPath: folderPath, cloudFolder: store.value.handoffCloudWatchFolder)
            Toggle(FL("下载完成时在首页提醒"), isOn: Binding(get: {
                Self.shownReminds(stored: store.value.handoffRemindsWhenDownloaded, folderPath: folderPath,
                                  cloudFolder: store.value.handoffCloudWatchFolder)
            }, set: { session.handoffArrivals.setReminds($0) }))
                .disabled(!ready)
            if !ready { SettingsNote(text: FL("先选择下载文件夹，或在网盘里设好云下载的存放文件夹。")) }
            SettingsNote(text: FL("Flayer 只负责把链接交给下载软件，自己不下载、不做种。下载完成后的视频播放过才会进入最近播放。"))
        }
        .onAppear { if fixedInputs == nil { loaded.value = .live(session.handoff) } }
    }

    // MARK: Method

    /// The picker shows what "automatic" resolves to, and storing a choice makes it explicit.
    private func modeBinding(_ inputs: HandoffSettingsInputs) -> Binding<HandoffMode> {
        Binding(get: { inputs.shownMode(stored: store.value.handoffMode, storedBundleID: store.value.handoffApplicationBundleID) }, set: { store.value.handoffMode = $0 })
    }

    // MARK: Downloader

    @ViewBuilder private func downloaderRow(_ inputs: HandoffSettingsInputs) -> some View {
        let apps = inputs.localApplications
        if let first = apps.first {
            SettingsPickerRow(title: FL("下载软件"), selection: Binding(
                get: { inputs.shownDownloader(storedBundleID: store.value.handoffApplicationBundleID) },
                set: {
                    store.value.handoffApplicationBundleID = HandoffSettingsInputs.storedDownloader(forSelection: $0)
                    store.value.handoffMode = HandoffSettingsInputs.mode(afterPickingDownloader: $0, current: store.value.handoffMode,
                                                                           automaticPrefersCloud: inputs.automaticPrefersCloud)
                }
            ), items: [("", FL("系统默认（\(verbatim: first.displayName)）"))] + apps.dropFirst().map { ($0.bundleIdentifier, $0.displayName) })
        } else {
            SettingsNote(text: FL("没有找到能下载磁力链接的软件。"))
        }
    }

    // MARK: Folder

    static func canRemind(folderPath: String?, cloudFolder: HandoffCloudFolder?) -> Bool {
        folderPath != nil || cloudFolder?.folder != nil
    }
    /// With neither folder, draw the switch off without changing the user's saved preference.
    static func shownReminds(stored: Bool, folderPath: String?, cloudFolder: HandoffCloudFolder? = nil) -> Bool {
        stored && canRemind(folderPath: folderPath, cloudFolder: cloudFolder)
    }

    private var folderPath: String? { store.value.handoffLocalWatchFolder }

    private var folderRow: some View {
        let shown = folderPath.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? FL("未选择")
        return FolderPathRow(label: FL("下载文件夹"), probe: "handoff.folder.label") {
            Text(verbatim: shown)
                .flayerFont(.cardCaption)
                .foregroundStyle(FlayerPalette.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .flayerFullText(folderPath)
                .flayerLayoutProbe("handoff.folder.path")
            SettingsButton(FL("选择…"), action: chooseFolder).flayerLayoutProbe("handoff.folder.choose")
            SettingsButton(FL("清除", context: "folder")) { session.handoffArrivals.setLocalFolder(nil) }
                .disabled(folderPath == nil)
                .flayerLayoutProbe("handoff.folder.clear")
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = FL("选择")
        panel.directoryURL = folderPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        guard panel.runModal() == .OK, let url = panel.url else { return }
        session.handoffArrivals.setLocalFolder(url)
    }
}
