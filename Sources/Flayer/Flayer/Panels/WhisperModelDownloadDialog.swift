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
    private let downloader: WhisperModelDownloading
    private let finish: (WhisperProvisionOutcome) -> Void
    private var task: Task<Void, Never>?
    private var lastRun: Task<Void, Never>?
    private var finished = false
    private var downloadedModel: URL?
    private var downloadedVAD: URL?

    init(requirement: WhisperDownloadRequirement, downloader: WhisperModelDownloading, finish: @escaping (WhisperProvisionOutcome) -> Void) {
        self.requirement = requirement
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

    /// The files that are still to be fetched, in order: the speech model, then the VAD model.
    var pending: [WhisperModelEntry] {
        var list: [WhisperModelEntry] = []
        if requirement.needsModel, downloadedModel == nil, let model = selectedModel { list.append(model) }
        if requirement.needsVAD, downloadedVAD == nil { list.append(WhisperModelCatalog.vad) }
        return list
    }

    /// "190.1 MB, plus the voice detection model 0.9 MB", or one size alone.
    var sizeText: String {
        let model = selectedModel
        let vad = requirement.needsVAD ? WhisperModelCatalog.vad : nil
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
        for entry in [selectedModel, requirement.needsVAD ? WhisperModelCatalog.vad : nil].compactMap({ $0 }) where !sources.contains(entry.sourceDescription) {
            sources.append(entry.sourceDescription)
        }
        return sources.joined(separator: "\n")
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
    static func present(_ requirement: WhisperDownloadRequirement, window: NSWindow?, downloader: WhisperModelDownloading? = nil) async -> WhisperProvisionOutcome {
        let engine = downloader ?? WhisperModelDownloader(modelsFolder: requirement.folder)
        var model: WhisperModelDownloadModel?
        let outcome: WhisperProvisionOutcome? = await FlayerDialog.run(window: window, width: FlayerMetrics.dialogWidth) { finish in
            let created = WhisperModelDownloadModel(requirement: requirement, downloader: engine, finish: { finish($0) })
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

/// The dialog's content: three pages (consent, progress, failure) laid over each other so that the dialog, which is sized once when
/// it opens, is as tall as the tallest of them; one page is visible. The buttons are one row under them.
struct WhisperModelDownloadView: View {
    @ObservedObject var model: WhisperModelDownloadModel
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
            ZStack(alignment: .topLeading) {
                ForEach(Page.allCases, id: \.self) { page in
                    pageView(page)
                        .opacity(visible == page ? 1 : 0)
                        .allowsHitTesting(visible == page)
                        .accessibilityHidden(visible != page)
                }
            }
            buttons
        }
        .padding(FlayerSpace.xl)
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
        case .consent: return model.requirement.needsModel ? FL("需要下载 Whisper 模型") : FL("需要下载语音检测模型")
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
        return model.requirement.needsModel ? FL("转写在这台 Mac 上离线进行，第一次使用要先下载模型。") : FL("语音检测模型能让转写跳过没有人声的片段。")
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

    /// 大小, 来源 and 保存到: what is being fetched and where it goes. The consent page shows them under the model picker and the two other pages
    /// under their own content, so that the three pages hold the same facts and are about as tall as each other.
    @ViewBuilder private var detailRows: some View {
        FlayerDialogRow(label: FL("大小")) { value(model.sizeText) }
        FlayerDialogRow(label: FL("来源")) { value(model.sourceText) }
        FlayerDialogRow(label: FL("保存到")) {
            FlayerPathLabel(path: model.folderText, maxLines: FlayerMetrics.destinationNameLines)
        }
    }

    private var consentBody: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.sm) {
            FlayerForm(minimumColumn: FlayerMetrics.formLabelColumn * max(textScale, 1)) {
                if model.requirement.needsModel {
                    FlayerDialogRow(label: FL("模型")) {
                        FlayerChoiceMenu(label: FL("模型"), selection: $model.selectedID,
                                         items: model.requirement.choices.map { ($0.id, $0.displayName) })
                        if model.selectedModel?.isRecommended == true { FlayerBadge(text: FL("推荐"), tone: .accent) }
                    }
                    if let hint = model.selectedModel?.hint {
                        Text(hint).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                detailRows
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
            FlayerForm(minimumColumn: FlayerMetrics.formLabelColumn * max(textScale, 1)) { detailRows }
            FlayerDialogMessage(text: FL("下载后会校验文件，校验不符的文件不会被使用。"))
        }
    }

    private var failureBody: some View {
        let text: String
        if case .failed(let error) = model.phase { text = error.localizedDescription } else { text = WhisperDownloadError.longestDescription }
        return VStack(alignment: .leading, spacing: FlayerSpace.md) {
            FlayerStatusNotice(symbol: "exclamationmark.triangle.fill", tint: FlayerPalette.warning, text: text, balanced: true)
            FlayerForm(minimumColumn: FlayerMetrics.formLabelColumn * max(textScale, 1)) { detailRows }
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
