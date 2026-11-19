import AppKit
import SwiftUI

/// Snapshot surfaces of the Whisper model download: the consent dialog, its progress and failure states, and the 已下载模型 section of
/// 设置 › 扩展. Every state is injected; no request is made and no model folder is read.
extension FlayerRenderSurfaces {
    /// A downloader that is never asked to do anything: the dialog's states are set directly.
    private final class IdleDownloader: WhisperModelDownloading {
        func download(_ entry: WhisperModelEntry, progress: @escaping @Sendable (WhisperDownloadProgress) -> Void) async throws -> URL {
            throw WhisperDownloadError.cancelled
        }
        func cancel() {}
    }

    private static let modelsFolder = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Library/Application Support/Flayer/Models", isDirectory: true)

    private static func consentRequirement(needsModel: Bool, vadMissing: Bool = true) -> WhisperDownloadRequirement {
        if needsModel {
            return WhisperDownloadRequirement(folder: modelsFolder, readyModel: nil, choices: WhisperModelCatalog.entries,
                                              preselected: WhisperModelCatalog.recommended, needsVAD: vadMissing, existingVAD: nil)
        }
        return WhisperDownloadRequirement(folder: modelsFolder, readyModel: modelsFolder.appendingPathComponent("ggml-small-q5_1.bin"), choices: [],
                                          preselected: nil, needsVAD: true, existingVAD: nil)
    }

    private static func downloadDialog(_ name: String, requirement: WhisperDownloadRequirement, note: String,
                                       phase: WhisperModelDownloadModel.Phase = .consent, progress: WhisperDownloadProgress? = nil,
                                       current: WhisperModelEntry? = nil, selected: String? = nil) -> FlayerRenderSurface {
        .init(name: name, group: "dialog") { env in
            let model = WhisperModelDownloadModel(requirement: requirement, downloader: IdleDownloader(), finish: { _ in })
            if let selected { model.selectedID = selected }
            model.showForSnapshot(phase: phase, progress: progress, current: current)
            var built = dialog(env, width: FlayerMetrics.dialogWidth) { WhisperModelDownloadView(model: model) }
            built.notes.append(note)
            return built
        }
    }

    // MARK: Settings section

    private static func installed(_ name: String, _ bytes: Int64) -> WhisperFolderFile { WhisperFolderFile(name: name, bytes: bytes) }

    private static func modelsSection(_ name: String, files: [WhisperFolderFile], width: CGFloat = 640, height: CGFloat = 340, note: String) -> FlayerRenderSurface {
        .init(name: name, group: "settings", size: CGSize(width: width, height: height)) { env in
            env.fixture.apply(.playing)
            let model = WhisperModelListModel(folder: modelsFolder, listFiles: { _ in files })
            let content = Form { WhisperModelsSettingsSection(model: model) }
                .formStyle(.grouped)
                .tint(FlayerPalette.accent)
                .flayerTextScaleRoot()
            var built = FlayerRenderBuilt(view: env.host(content))
            built.size = CGSize(width: width, height: height)
            built.titled = true
            built.title = FL("Flayer 设置")
            built.notes.append("The Downloaded Models section of Settings › Extensions on its own, with the list injected; no folder was read.")
            built.notes.append(note)
            return built
        }
    }

    static let aiModels: [FlayerRenderSurface] = [
        downloadDialog("dialog-whisper-model-consent", requirement: consentRequirement(needsModel: true),
                       note: "Consent state: the recommended model is selected, the VAD model is added, nothing has been downloaded."),
        downloadDialog("dialog-whisper-model-consent-vad-only", requirement: consentRequirement(needsModel: false),
                       note: "Consent state when a speech model is already there and only the VAD model is missing."),
        downloadDialog("dialog-whisper-model-progress", requirement: consentRequirement(needsModel: true),
                       note: "Progress state at 58 %: received and total size, speed, time left.",
                       phase: .downloading, progress: WhisperDownloadProgress(receivedBytes: 110_249_000, expectedBytes: 190_085_487, bytesPerSecond: 12_400_000),
                       current: WhisperModelCatalog.recommended),
        downloadDialog("dialog-whisper-model-checksum", requirement: consentRequirement(needsModel: true),
                       note: "Failure state after a file that did not match the catalogue's SHA-256 (the file is already deleted).",
                       phase: .failed(.checksumMismatch)),
        downloadDialog("dialog-whisper-model-space", requirement: consentRequirement(needsModel: true),
                       note: "Failure state when the volume has too little room (file plus 10 %).",
                       phase: .failed(.notEnoughSpace(needed: 209_094_035, available: 120_000_000))),
        downloadDialog("dialog-whisper-model-network", requirement: consentRequirement(needsModel: true),
                       note: "Failure state after a transport failure.",
                       phase: .failed(.network)),
        modelsSection("settings-whisper-models", files: [installed("ggml-small-q5_1.bin", 190_085_487), installed("ggml-large-v3-turbo-q5_0.bin", 574_041_195),
                                                         installed(WhisperModelLayout.vadModelName, 885_098)],
                      note: "Two catalogue models (the recommended one first) and the VAD model."),
        modelsSection("settings-whisper-models-custom", files: [installed("ggml-small-q5_1.bin", 190_085_487), installed("ggml-large-v3-turbo-finetuned-for-lectures-q5_0.bin", 574_041_195),
                                                                installed(WhisperModelLayout.legacyVADModelName, 3_000_000)],
                      note: "A file the person put there is listed under its file name; the legacy VAD file counts as the VAD model."),
        modelsSection("settings-whisper-models-narrow", files: [installed("ggml-small-q5_1.bin", 190_085_487), installed("ggml-large-v3-turbo-finetuned-for-lectures-q5_0.bin", 574_041_195),
                                                                installed(WhisperModelLayout.vadModelName, 885_098)], width: 400, height: 460,
                      note: "A narrow settings pane: rows that do not fit on one line stack (name above, size and Delete button below), all rows together."),
        modelsSection("settings-whisper-models-empty", files: [], note: "No model file: the empty list."),
    ]
}
