import AppKit
import SwiftUI

/// 设置 › 扩展 › 已下载模型: the model files in the models folder (the catalogue's name when the file is known, else its file name,
/// and its size) with 删除 (after a confirmation; refused while a transcription is using the file), 下载模型… (the same dialog the
/// transcription panel shows) and 在访达中显示. The rows are `WhisperModelListModel`'s; this view has no logic of its own.
struct WhisperModelsSettingsSection: View {
    @StateObject private var model: WhisperModelListModel
    @StateObject private var host = FlayerDialogWindowHolder()

    init(model: WhisperModelListModel? = nil) {
        _model = StateObject(wrappedValue: model ?? WhisperModelListModel())
    }

    private var isEmpty: Bool { model.rows.isEmpty && model.discovered.isEmpty }

    var body: some View {
        Group {
            Section(FL("已下载模型")) {
                // The rows of the list decide together whether they fit on one line (D5).
                FlayerArrangementGroup {
                    if isEmpty {
                        if model.isSearching {
                            HStack(spacing: FlayerSpace.sm) {
                                ProgressView().controlSize(.small)
                                caption(FL("正在查找 Whisper 模型…"))
                            }
                            .accessibilityElement(children: .combine)
                        } else {
                            caption(FL("没有在这台 Mac 上找到 Whisper 模型。"))
                        }
                    }
                    ForEach(model.rows) { row in
                        WhisperModelRow(row: row, verification: model.available(row)?.verification) { confirmDelete(row) }
                    }
                }
                // Two capsules, each as wide as its text; a row too narrow for both wraps (G2c). With no model the download is the primary one.
                FlayerFlowLayout(spacing: FlayerSpace.sm) {
                    SettingsButton(FL("下载模型…"), prominent: isEmpty && !model.isSearching) { download() }
                        .disabled(manualRequirement == nil)
                    SettingsButton(FL("在访达中显示")) { reveal() }
                }
                .background(FlayerDialogWindowReader(holder: host))
                caption(FL("模型只保存在这台 Mac 上。删除后，下次转写会再次询问是否下载。"))
                if let text = model.message { caption(text) }
            }
            if !model.discovered.isEmpty {
                // Found elsewhere: usable in place, never deleted from here.
                Section(FL("在这台 Mac 上发现的模型")) {
                    FlayerArrangementGroup {
                        ForEach(model.discovered) { found in DiscoveredWhisperModelRow(model: found) }
                    }
                    caption(FL("这些模型不在 Flayer 的文件夹里，只能使用，不能在这里删除。"))
                }
            }
        }
        .onAppear { WhisperPartialFiles.removeStale(in: model.folder); model.refresh() }
        .task { if model.searchesOnAppear { await model.search() } }
    }

    /// A grey note under the rows: the settings caption style, as `SettingsNote` draws it.
    private func caption(_ text: String) -> some View {
        Text(text).settingsCaption().fixedSize(horizontal: false, vertical: true)
    }

    private var manualRequirement: WhisperDownloadRequirement? {
        WhisperProvisioning.manualRequirement(folder: model.folder, files: model.rows.map { WhisperFolderFile(name: $0.fileName, bytes: $0.bytes) })
    }

    private func download() {
        guard let requirement = manualRequirement else { return }
        let window = host.window
        Task { @MainActor in
            _ = await WhisperModelDownloadDialog.present(requirement, window: window, isManual: true)
            model.refresh()
        }
    }

    private func reveal() {
        try? FileManager.default.createDirectory(at: model.folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        NSWorkspace.shared.open(model.folder)
    }

    private func confirmDelete(_ row: WhisperInstalledModel) {
        // A file that a transcription is using is refused without asking.
        guard !model.isInUse(row) else { model.delete(row); return }
        let alert = NSAlert()
        alert.messageText = FL("删除“\(row.displayName)”？")
        alert.informativeText = row.isInCatalogue ? FL("文件会从这台 Mac 上删除。需要时可以重新下载。") : FL("文件会从这台 Mac 上删除，Flayer 无法恢复它。")
        alert.addButton(withTitle: FL("删除", context: "model"))
        alert.addButton(withTitle: FL("取消"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        model.delete(row)
    }
}

/// One model file: its name (with the 推荐 badge for the recommended one), its size and 删除. On one line when it fits, else the name
/// above and size and button below it.
struct WhisperModelRow: View {
    let row: WhisperInstalledModel
    /// Whether the search verified the file (its hash matched the catalogue); nil while no search result is known.
    var verification: WhisperAvailableModel.Verification? = nil
    let onDelete: () -> Void

    var body: some View {
        FlayerArrangedRow {
            HStack(alignment: .center, spacing: FlayerSpace.sm) {
                name.fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
                size
                deleteButton
            }
        } narrowest: {
            HStack(alignment: .center, spacing: FlayerSpace.sm) {
                name.fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
                size
                deleteButton
            }
        } stacked: {
            VStack(alignment: .leading, spacing: FlayerSpace.xs) {
                name.fixedSize(horizontal: false, vertical: true)
                HStack(alignment: .center, spacing: FlayerSpace.sm) {
                    size
                    Spacer(minLength: 0)
                    deleteButton
                }
            }
        }
    }

    private var name: some View {
        HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.xs) {
            // A file name the person chose may be long and has no word breaks: two lines at most, cut in the middle (G2d), the whole name as the tooltip.
            Text(verbatim: row.displayName).roomFormTitle().multilineTextAlignment(.leading).lineLimit(2).truncationMode(.middle).help(row.displayName)
            if row.isRecommended { FlayerBadge(text: FL("推荐"), tone: .accent) }
            if let verification { FlayerBadge(text: verification == .verified ? FL("已验证") : FL("未验证"), tone: verification == .verified ? .success : .warning) }
        }
    }

    private var size: some View {
        Text(verbatim: row.sizeText).foregroundStyle(FlayerPalette.textSecondary).monospacedDigit().fixedSize()
    }

    private var deleteButton: some View {
        SettingsButton(FL("删除", context: "model"), role: .destructive, action: onDelete)
            .accessibilityLabel(FL("删除 \(row.displayName)"))
    }
}

/// A model found elsewhere on this Mac: its name and size, where it was found and whether it is verified (the search's own wording).
/// Read only: there is no delete button, the file is not Flayer's.
struct DiscoveredWhisperModelRow: View {
    let model: WhisperAvailableModel

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
            HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.sm) {
                Text(verbatim: model.displayName).roomFormTitle().lineLimit(2).truncationMode(.middle).help(model.url.path)
                Spacer(minLength: 0)
                Text(verbatim: model.sizeText).foregroundStyle(FlayerPalette.textSecondary).monospacedDigit().fixedSize()
                FlayerBadge(text: model.verificationText, tone: model.verification == .verified ? .success : .warning)
            }
            Text(verbatim: model.sourceText).settingsCaption().lineLimit(1).truncationMode(.middle)
        }
        .accessibilityElement(children: .combine)
    }
}
