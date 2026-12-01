import AppKit
import SwiftUI

// The consent / progress / failure dialog for Whisper model downloads.
//
// How a caller uses it (see lab/impl/ai-10-models.md):
//
//     switch WhisperProvisioning.decideOnDisk(chosen: modelURL) {
//     case .ready(let model, let vad): run(model, vad)
//     case .download(let requirement):
//         switch await WhisperModelDownloadDialog.present(requirement, window: session.window) {
//         case .ready(let model, let vad): run(model, vad)
//         case .cancelled, .failed: stop
//         }
//     }
//
// Nothing is downloaded before the person presses 下载. The logic lives in `WhisperModelDownloadModel`, which is driven by an injected
// `WhisperModelDownloading` and has no window, so the states and their transitions are tested without one.

// MARK: - View model

@MainActor
final class WhisperModelDownloadModel: ObservableObject {
    enum Phase: Equatable {
        case consent
        case downloading
        case failed(WhisperDownloadError)
    }

    @Published private(set) var phase: Phase = .consent
    @Published private(set) var progress: WhisperDownloadProgress?
    /// The file being downloaded now.
    @Published private(set) var current: WhisperModelEntry?
    /// The speech model the picker has selected (only meaningful while `requirement.needsModel`).
    @Published var selectedID: String

    let requirement: WhisperDownloadRequirement
    /// Catalogue files already on this Mac, by entry id, with their verification: listed in the grouped list but not downloadable.
    let onDisk: [String: WhisperAvailableModel.Verification]
    /// The version of the voice detection model that ships inside Flayer ("v5.1.2"), nil when none is bundled; shown as a badge on
    /// the newer add-on.
    let bundledVADVersion: String?
    /// Opened from 下载模型… (the person asked for it), not because a run needs a model: the title says so.
    let isManual: Bool
    /// Called by the view after the page it shows changed (consent to progress): the presenter fits the window to the new page.
    var onPageChange: (() -> Void)?
    private let downloader: WhisperModelDownloading
    private let finish: (WhisperProvisionOutcome) -> Void
    private var task: Task<Void, Never>?
    private var lastRun: Task<Void, Never>?
    private var finished = false
    private var downloadedModel: URL?
    private var downloadedVAD: URL?

    init(requirement: WhisperDownloadRequirement, downloader: WhisperModelDownloading,
         onDisk: [String: WhisperAvailableModel.Verification] = [:], bundledVADVersion: String? = nil, isManual: Bool = false,
         finish: @escaping (WhisperProvisionOutcome) -> Void) {
        self.requirement = requirement
        self.onDisk = onDisk
        self.bundledVADVersion = bundledVADVersion
        self.isManual = isManual
        self.downloader = downloader
        self.finish = finish
        selectedID = (requirement.preselected ?? WhisperModelCatalog.recommended).id
    }

    // MARK: What the consent text says

    /// The speech model the person is about to download, nil when only the VAD model is.
    var selectedModel: WhisperModelEntry? {
        guard requirement.needsModel else { return nil }
        return requirement.choices.first { $0.id == selectedID } ?? requirement.choices.first
    }

    var groupedChoices: [WhisperModelGroupItems] { requirement.groupedChoices }

    /// The groups of the grouped list (spec 3.5): the models offered, the catalogue files already on this Mac (listed, not
    /// downloadable), the voice detection model that comes with the download, and the newer add-on when a copy is bundled.
    var listGroups: [WhisperModelGroupItems] {
        var entries = requirement.choices
        for entry in WhisperModelCatalog.entries where onDisk[entry.id] != nil && !entries.contains(entry) { entries.append(entry) }
        entries.sort { (WhisperModelCatalog.order(ofFileName: $0.fileName) ?? .max) < (WhisperModelCatalog.order(ofFileName: $1.fileName) ?? .max) }
        if requirement.needsVAD { entries.append(requirement.vadEntry) }
        if bundledVADVersion != nil, let newest = WhisperModelCatalog.vadEntries.last, !entries.contains(newest) { entries.append(newest) }
        return WhisperModelCatalog.groups(for: entries)
    }

    /// A row the person can select: a speech model that is offered and not already on this Mac.
    func isSelectable(_ entry: WhisperModelEntry) -> Bool {
        entry.kind == .speech && onDisk[entry.id] == nil && requirement.choices.contains(entry)
    }

    /// The selectable rows in list order (Up and Down move over them).
    var selectableIDs: [String] { listGroups.flatMap(\.entries).filter(isSelectable).map(\.id) }

    /// Up (-1) or Down (+1) in the list: the next selectable row, staying at the ends.
    func moveSelection(by step: Int) {
        let ids = selectableIDs
        guard !ids.isEmpty else { return }
        let index = ids.firstIndex(of: selectedID) ?? (step > 0 ? -1 : ids.count)
        selectedID = ids[min(max(index + step, 0), ids.count - 1)]
    }
    var consentEntries: [WhisperModelEntry] { requirement.consentEntries(for: selectedModel) }

    /// The files that are still to be fetched, in order: the speech model, then the VAD model.
    var pending: [WhisperModelEntry] {
        var list: [WhisperModelEntry] = []
        if requirement.needsModel, downloadedModel == nil, let model = selectedModel { list.append(model) }
        if requirement.needsVAD, downloadedVAD == nil { list.append(requirement.vadEntry) }
        return list
    }

    /// "190.1 MB, plus the voice detection model 0.9 MB", or one size alone.
    var sizeText: String {
        let model = selectedModel
        let vad = requirement.needsVAD ? requirement.vadEntry : nil
        switch (model, vad) {
        case let (model?, vad?): return FL("\(WhisperModelCatalog.sizeText(model.bytes))，另加语音检测模型 \(WhisperModelCatalog.sizeText(vad.bytes))")
        case let (model?, nil): return WhisperModelCatalog.sizeText(model.bytes)
        case let (nil, vad?): return WhisperModelCatalog.sizeText(vad.bytes)
        case (nil, nil): return ""
        }
    }

    /// The host and repository of the files, as the consent text names the source ("huggingface.co/ggerganov/whisper.cpp").
    var sourceText: String {
        var sources: [String] = []
        for entry in consentEntries where !sources.contains(entry.sourceDescription) {
            sources.append(entry.sourceDescription)
        }
        return sources.joined(separator: "\n")
    }

    var licenceText: String {
        var licences: [String] = []
        for entry in consentEntries where !licences.contains(entry.licenceIdentifier) {
            licences.append(entry.licenceIdentifier)
        }
        return licences.joined(separator: "\n")
    }

    /// The licences of the files as SPDX identifiers ("MIT", "Apache-2.0"), one per line.
    var spdxLicenceText: String {
        licenceText.split(separator: "\n").map { Self.spdx(String($0)) }.joined(separator: "\n")
    }

    /// The SPDX spelling of the catalogue's licence id.
    static func spdx(_ identifier: String) -> String {
        switch identifier.lowercased() {
        case "mit": return "MIT"
        case "apache-2.0": return "Apache-2.0"
        default: return identifier
        }
    }

    /// The language caption of a row: 多语言, 日语, 英语, 日语、英语; the add-on's purpose for the voice detection model.
    static func languagesText(_ entry: WhisperModelEntry) -> String {
        switch entry.languages {
        case .multilingual: return FL("多语言")
        case .independent: return FL("跳过没有人声的片段")
        case .specific(let codes):
            let names = codes.map { code -> String in
                switch code {
                case "ja": return FL("日语")
                case "en": return FL("英语")
                default: return code
                }
            }
            return names.joined(separator: FL("、"))
        }
    }

    /// "ggerganov · MIT · 多语言".
    static func captionText(_ entry: WhisperModelEntry) -> String {
        [entry.publisher, spdx(entry.licenceIdentifier), languagesText(entry)].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// What VoiceOver reads for a row: "large-v3 量化版，1.08 GB，ggerganov，MIT 许可，多语言".
    static func spokenText(_ entry: WhisperModelEntry) -> String {
        FL("\(verbatim: entry.displayName)，\(verbatim: WhisperModelCatalog.sizeText(entry.bytes))，\(verbatim: entry.publisher)，\(verbatim: spdx(entry.licenceIdentifier)) 许可，\(verbatim: languagesText(entry))")
    }

    var folderText: String { (requirement.folder.path as NSString).abbreviatingWithTildeInPath }

    // MARK: Progress text

    /// "318 MB / 547 MB · 12.4 MB/s · 剩余不到 1 分钟": the received and total sizes, the speed once there is one, the time left once
    /// it can be told.
    static func progressText(_ progress: WhisperDownloadProgress) -> String {
        var parts = ["\(WhisperModelCatalog.sizeText(progress.receivedBytes)) / \(WhisperModelCatalog.sizeText(progress.expectedBytes))"]
        if progress.bytesPerSecond > 1 { parts.append(FL("\(FlayerFileFacts.size(Int64(progress.bytesPerSecond)))/秒")) }
        if let seconds = progress.secondsRemaining, let remaining = HomeRules.remainingText(seconds: seconds) { parts.append(remaining) }
        return parts.joined(separator: " · ")
    }

    // MARK: Actions

    /// 下载 (from the consent state) and 重新下载 (from a failure): fetches what is still missing, one file after the other.
    func start() {
        guard phase == .consent || isFailed, task == nil, !finished else { return }
        phase = .downloading
        progress = nil
        let run = Task<Void, Never> { [weak self] in if let self { await self.run() } }
        task = run
        lastRun = run
    }

    /// Returns when the download that `start()` began has ended (tests wait on this).
    func waitForDownload() async { await lastRun?.value }

    private var isFailed: Bool { if case .failed = phase { return true } else { return false } }

    private func run() async {
        for entry in pending {
            current = entry
            progress = WhisperDownloadProgress(receivedBytes: 0, expectedBytes: entry.bytes, bytesPerSecond: 0)
            do {
                let url = try await downloader.download(entry) { [weak self] value in
                    Task { @MainActor in self?.apply(value, for: entry.id) }
                }
                if entry.kind == .vad { downloadedVAD = url } else { downloadedModel = url }
            } catch {
                task = nil
                let failure = (error as? WhisperDownloadError) ?? .network
                if failure == .cancelled || Task.isCancelled { completeAfterStop() } else { phase = .failed(failure) }
                return
            }
        }
        task = nil
        guard let model = requirement.readyModel ?? downloadedModel else { completeAfterStop(); return }
        complete(.ready(model: model, vad: downloadedVAD ?? requirement.existingVAD))
    }

    private func apply(_ value: WhisperDownloadProgress, for id: String) {
        guard phase == .downloading, current?.id == id else { return }
        progress = value
    }

    /// 取消: before a download it closes the dialog; during one it stops the transfer and removes the partial file; after a failure
    /// it closes the dialog.
    func cancel() {
        switch phase {
        case .consent:
            completeAfterStop()
        case .downloading:
            downloader.cancel()
            task?.cancel()
            // The running task reports the cancellation itself; a task that has not started yet is answered here.
            if task == nil { completeAfterStop() }
        case .failed(let error):
            if let model = requirement.readyModel ?? downloadedModel {
                complete(.ready(model: model, vad: downloadedVAD ?? requirement.existingVAD))
            } else {
                complete(.failed(error))
            }
        }
    }

    /// Snapshots only: puts the model into a state without running a download.
    func showForSnapshot(phase: Phase, progress: WhisperDownloadProgress? = nil, current: WhisperModelEntry? = nil) {
        self.phase = phase
        self.progress = progress
        self.current = current
    }

    /// The dialog's window went away under the model: stop whatever runs; no answer is wanted any more.
    func abort() {
        guard !finished else { return }
        finished = true
        downloader.cancel()
        task?.cancel()
    }

    /// The answer after a stop: with a speech model in hand the run can go on without the VAD model, else it is cancelled.
    private func completeAfterStop() {
        if let model = requirement.readyModel ?? downloadedModel { complete(.ready(model: model, vad: downloadedVAD ?? requirement.existingVAD)) } else { complete(.cancelled) }
    }

    private func complete(_ outcome: WhisperProvisionOutcome) {
        guard !finished else { return }
        finished = true
        finish(outcome)
    }
}

extension WhisperDownloadError {
    /// The longest of the messages the dialog can show, so that the dialog can be made tall enough for any of them.
    static var longestDescription: String {
        let all: [WhisperDownloadError] = [.checksumMismatch, .wrongSize(expected: 0, actual: 0), .redirectRefused, .httpStatus(503), .network, .cannotWrite,
                                           .notEnoughSpace(needed: 1_624_555_275, available: 999_999_999)]
        return all.compactMap(\.errorDescription).max { $0.count < $1.count } ?? ""
    }
}

// MARK: - Presenting

@MainActor
enum WhisperModelDownloadDialog {
    /// Shows the consent dialog for `requirement` as a sheet on `window` (a centred panel without one) and answers when it ends:
    /// `.ready` with the files to run with (after a successful download the caller starts the transcription), `.cancelled`, or
    /// `.failed`. `downloader` is for tests; the default downloads into the requirement's folder.
    static func present(_ requirement: WhisperDownloadRequirement, window: NSWindow?, downloader: WhisperModelDownloading? = nil,
                        onDisk: [String: WhisperAvailableModel.Verification] = [:], isManual: Bool = false) async -> WhisperProvisionOutcome {
        let engine = downloader ?? WhisperModelDownloader(modelsFolder: requirement.folder)
        var model: WhisperModelDownloadModel?
        let outcome: WhisperProvisionOutcome? = await FlayerDialog.run(window: window, width: FlayerMetrics.dialogWidth, presented: { panel in
            // The dialog is as tall as its page: after the click on 下载 the window shrinks from the model list to the progress page.
            model?.onPageChange = { [weak panel] in
                guard let panel, let content = panel.contentView else { return }
                panel.setContentSize(content.fittingSize)
            }
        }) { finish in
            let created = WhisperModelDownloadModel(requirement: requirement, downloader: engine, onDisk: onDisk, isManual: isManual,
                                                    finish: { finish($0) })
            model = created
            return WhisperModelDownloadView(model: created)
        }
        // A downloader made here ends with the dialog; one that was passed in belongs to the caller.
        defer { if downloader == nil { (engine as? WhisperModelDownloader)?.invalidate() } }
        // nil: the window under the sheet (or the panel) was closed; whatever runs is stopped.
        guard let outcome else { model?.abort(); return .cancelled }
        return outcome
    }
}

// MARK: - View

/// The dialog's content: the consent page (with the model list, the tall one), or the progress and failure pages, which lie over each
/// other so that they are one height. The dialog is as tall as the page it shows; the presenter resizes the window when the page
/// changes (`WhisperModelDownloadDialog.present`). The buttons are one row under the page.
struct WhisperModelDownloadView: View {
    @ObservedObject var model: WhisperModelDownloadModel
    /// Snapshots only: the grouped list is drawn scrolled to its end.
    var scrolledToEnd = false
    @Environment(\.flayerTextScale) private var textScale

    private enum Page: CaseIterable { case consent, progress, failure }

    private var visible: Page {
        switch model.phase {
        case .consent: return .consent
        case .downloading: return .progress
        case .failed: return .failure
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.lg) {
            if visible == .consent {
                pageView(.consent)
            } else {
                // The two pages after the click lie over each other, so that a failed run does not change the dialog's height.
                ZStack(alignment: .topLeading) {
                    ForEach([Page.progress, .failure], id: \.self) { page in
                        pageView(page)
                            .opacity(visible == page ? 1 : 0)
                            .allowsHitTesting(visible == page)
                            .accessibilityHidden(visible != page)
                    }
                }
            }
            buttons
        }
        .padding(FlayerSpace.xl)
        .onChange(of: visible) { _, _ in model.onPageChange?() }
    }

    // MARK: Pages

    private func pageView(_ page: Page) -> some View {
        VStack(alignment: .leading, spacing: FlayerSpace.lg) {
            header(title: title(page), message: message(page), failed: page == .failure)
            switch page {
            case .consent: consentBody
            case .progress: progressBody
            case .failure: failureBody
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func title(_ page: Page) -> String {
        let item = model.current ?? model.selectedModel ?? WhisperModelCatalog.vad
        switch page {
        case .consent:
            guard model.requirement.needsModel else { return FL("需要下载语音检测模型") }
            return model.isManual ? FL("下载 Whisper 模型") : FL("需要下载 Whisper 模型")
        case .progress: return item.kind == .vad ? FL("正在下载语音检测模型") : FL("正在下载 \(item.displayName)")
        case .failure:
            guard case .failed(let error) = model.phase else { return FL("下载未完成") }
            switch error {
            case .notEnoughSpace: return FL("磁盘空间不足")
            case .checksumMismatch, .wrongSize: return FL("文件校验不符")
            default: return FL("下载未完成")
            }
        }
    }

    private func message(_ page: Page) -> String? {
        guard page == .consent else { return nil }
        return model.requirement.needsModel ? FL("转写在这台 Mac 上离线进行。选择一个模型：") : FL("语音检测模型能让转写跳过没有人声的片段。")
    }

    /// The badge square, the title and the description, as in `FlayerDialogFrame`.
    private func header(title: String, message: String?, failed: Bool = false) -> some View {
        HStack(alignment: message == nil ? .center : .top, spacing: FlayerSpace.md) {
            Image(systemName: failed ? "exclamationmark.triangle" : "arrow.down.circle")
                .font(.flayerGlyph(FlayerMetrics.dialogIconGlyph, weight: .semibold))
                .foregroundStyle(failed ? FlayerPalette.warning : FlayerPalette.accent)
                .frame(width: FlayerMetrics.actionIconTile, height: FlayerMetrics.actionIconTile)
                .background(RoundedRectangle(cornerRadius: FlayerRadius.iconTile, style: .continuous).fill(FlayerPalette.selectedFill))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                FlayerBalancedTitle(text: title, style: .sectionTitle, leading: true).foregroundStyle(FlayerPalette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                if let message { FlayerDialogMessage(text: message) }
            }
            Spacer(minLength: 0)
        }
    }

    /// 大小, 来源 and 保存到: what is being fetched and where it goes, on every page; 许可 only on the consent page, where the person
    /// agrees to the licence (the progress and failure pages are as they were).
    @ViewBuilder private func detailRows(showsLicence: Bool = false) -> some View {
        FlayerDialogRow(label: FL("大小")) { value(model.sizeText) }
        FlayerDialogRow(label: FL("来源")) { value(model.sourceText) }
        if showsLicence { FlayerDialogRow(label: FL("许可")) { value(model.spdxLicenceText) } }
        FlayerDialogRow(label: FL("保存到")) {
            FlayerPathLabel(path: model.folderText, maxLines: FlayerMetrics.destinationNameLines)
        }
    }

    private var consentBody: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.sm) {
            if model.requirement.needsModel {
                WhisperModelGroupedList(model: model, scrolledToEnd: scrolledToEnd)
            }
            FlayerForm(minimumColumn: FlayerMetrics.formLabelColumn * max(textScale, 1)) {
                detailRows(showsLicence: true)
            }
            FlayerDialogMessage(text: FL("下载后会校验文件，校验不符的文件不会被使用。"))
        }
    }

    private func value(_ text: String) -> some View {
        Text(text).flayerFont(.surfaceBody).foregroundStyle(FlayerPalette.textPrimary)
            .monospacedDigit()
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var progressBody: some View {
        let shown = model.progress ?? WhisperDownloadProgress(receivedBytes: 0, expectedBytes: model.current?.bytes ?? 0, bytesPerSecond: 0)
        return VStack(alignment: .leading, spacing: FlayerSpace.md) {
            VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                FlayerProgressBar(fraction: shown.fraction)
                Text(WhisperModelDownloadModel.progressText(shown))
                    .flayerFont(.surfaceBody).foregroundStyle(FlayerPalette.textSecondary).monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
            }
            FlayerForm(minimumColumn: FlayerMetrics.formLabelColumn * max(textScale, 1)) { detailRows() }
            FlayerDialogMessage(text: FL("下载后会校验文件，校验不符的文件不会被使用。"))
        }
    }

    private var failureBody: some View {
        let text: String
        if case .failed(let error) = model.phase { text = error.localizedDescription } else { text = WhisperDownloadError.longestDescription }
        return VStack(alignment: .leading, spacing: FlayerSpace.md) {
            FlayerStatusNotice(symbol: "exclamationmark.triangle.fill", tint: FlayerPalette.warning, text: text, balanced: true)
            FlayerForm(minimumColumn: FlayerMetrics.formLabelColumn * max(textScale, 1)) { detailRows() }
        }
    }

    // MARK: Buttons

    /// Cancel in every state; 下载 in the consent state and 重新下载 in the failure state. The row is as tall in each, so the dialog
    /// does not change height.
    private var buttons: some View {
        HStack(spacing: FlayerSpace.sm) {
            Spacer()
            FlayerPillButton(title: FL("取消"), style: .secondary, isCancel: true) { model.cancel() }
            switch model.phase {
            case .consent:
                FlayerPillButton(title: FL("下载"), style: .prominent, isDefault: true) { model.start() }
            case .failed:
                FlayerPillButton(title: FL("重新下载"), style: .prominent, isDefault: true) { model.start() }
            case .downloading:
                EmptyView()
            }
        }
    }
}

// MARK: - Grouped model list (spec 3.5)

/// The models of the consent page in groups (推荐, 通用, 日语, 英语, 附加组件), one row per file with its size, publisher, licence and
/// languages. Files already on this Mac are listed with their verification badge and cannot be chosen. The list takes the keyboard
/// focus: Up and Down move the selection over the rows that can be chosen; Return is the dialog's 下载, Esc its 取消.
struct WhisperModelGroupedList: View {
    @ObservedObject var model: WhisperModelDownloadModel
    var scrolledToEnd = false
    @FocusState private var focused: Bool

    /// The row id the list is scrolled to (centred) when it appears: the selected row, so that the selection is in view. nil for the
    /// snapshot that shows the end of the list, and when the selection is not a row of the list.
    static func initialScrollTarget(model: WhisperModelDownloadModel, scrolledToEnd: Bool) -> String? {
        guard !scrolledToEnd, model.selectableIDs.contains(model.selectedID) else { return nil }
        return model.selectedID
    }

    var body: some View {
        ScrollViewReader { proxy in
            FlayerScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: []) {
                    ForEach(model.listGroups) { group in
                        Text(WhisperModelGroupedList.title(group.group)).flayerFont(.groupLabel).foregroundStyle(FlayerPalette.textSecondary)
                            .padding(.horizontal, FlayerSpace.sm).padding(.vertical, FlayerSpace.xs)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(FlayerPalette.quietFill)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(group.entries) { entry in
                            ModelChoiceRow(entry: entry, isSelected: model.selectedID == entry.id && model.isSelectable(entry),
                                           isSelectable: model.isSelectable(entry), verification: model.onDisk[entry.id],
                                           bundledVADVersion: entry == WhisperModelCatalog.vadEntries.last ? model.bundledVADVersion : nil) {
                                model.selectedID = entry.id
                                focused = true
                            }
                            .id(entry.id)
                        }
                    }
                }
            }
            .defaultScrollAnchor(scrolledToEnd ? .bottom : nil)
            .onAppear { if let target = Self.initialScrollTarget(model: model, scrolledToEnd: scrolledToEnd) { proxy.scrollTo(target, anchor: .center) } }
            .frame(minHeight: 200, maxHeight: 280)
            .background(RoundedRectangle(cornerRadius: FlayerRadius.control, style: .continuous).fill(FlayerPalette.field))
            .clipShape(RoundedRectangle(cornerRadius: FlayerRadius.control, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: FlayerRadius.control, style: .continuous).strokeBorder(FlayerPalette.hairline, lineWidth: FlayerMetrics.hairlineWidth))
            .focusable()
            .focused($focused)
            .focusEffectDisabled()
            .onKeyPress(.upArrow) { model.moveSelection(by: -1); proxy.scrollTo(model.selectedID, anchor: .center); return .handled }
            .onKeyPress(.downArrow) { model.moveSelection(by: 1); proxy.scrollTo(model.selectedID, anchor: .center); return .handled }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(FL("模型"))
        }
    }

    /// The group titles of the list.
    static func title(_ group: WhisperModelGroup) -> String {
        switch group {
        case .recommended: return FL("推荐")
        case .general: return FL("通用")
        case .japanese: return FL("日语")
        case .english: return FL("英语")
        case .addOn: return FL("附加组件")
        }
    }
}

/// One file of the grouped list: name and "publisher · licence · languages", the size, and a badge (推荐, 已验证 / 未验证 for a file
/// already on this Mac, 已内置 for the add-on whose older version ships inside Flayer). The selected row has the system selection look.
struct ModelChoiceRow: View {
    let entry: WhisperModelEntry
    let isSelected: Bool
    let isSelectable: Bool
    let verification: WhisperAvailableModel.Verification?
    var bundledVADVersion: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: FlayerSpace.sm) {
                VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                    Text(verbatim: entry.displayName).foregroundStyle(isSelected ? AnyShapeStyle(Color.white) : AnyShapeStyle(FlayerPalette.textPrimary))
                        .lineLimit(1).truncationMode(.middle)
                    Text(WhisperModelDownloadModel.captionText(entry)).flayerFont(.cardCaption)
                        .foregroundStyle(isSelected ? AnyShapeStyle(Color.white.opacity(0.85)) : AnyShapeStyle(FlayerPalette.textSecondary))
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: FlayerSpace.sm)
                Text(verbatim: WhisperModelCatalog.sizeText(entry.bytes)).monospacedDigit()
                    .foregroundStyle(isSelected ? AnyShapeStyle(Color.white) : AnyShapeStyle(FlayerPalette.textSecondary))
                badge
            }
            .padding(.horizontal, FlayerSpace.sm)
            .padding(.vertical, FlayerSpace.xs)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: FlayerRadius.xs, style: .continuous)
                .fill(isSelected ? AnyShapeStyle(FlayerPalette.accent) : AnyShapeStyle(Color.clear))
                .padding(2))
            .contentShape(Rectangle())
        }
        // The list is one focus stop (arrow keys move the selection), so a row never takes focus itself; the style is the
        // project's plain style all the same, never the system one.
        .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(FlayerRadius.xs))).focusEffectDisabled()
        .focusable(false)
        .disabled(!isSelectable)
        .opacity(verification != nil ? 0.6 : 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(WhisperModelDownloadModel.spokenText(entry))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityHint(verification != nil ? FL("已在这台 Mac 上") : "")
    }

    @ViewBuilder private var badge: some View {
        if let verification {
            FlayerBadge(text: verification == .verified ? FL("已验证") : FL("未验证"), tone: verification == .verified ? .success : .warning)
        } else if let bundledVADVersion {
            FlayerBadge(text: FL("已内置 \(verbatim: bundledVADVersion)"), tone: .accent)
        } else if entry.isRecommended {
            FlayerBadge(text: FL("推荐"), tone: .accent)
        }
    }
}
