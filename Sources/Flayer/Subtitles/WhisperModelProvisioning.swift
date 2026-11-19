import Foundation

/// A file of the models folder, as far as the provisioning decision needs to know it.
struct WhisperFolderFile: Equatable, Sendable {
    let name: String
    let bytes: Int64
}

/// What has to be fetched before a Whisper transcription can start, and what the consent dialog offers for it.
struct WhisperDownloadRequirement: Equatable, Sendable {
    /// The models folder the files go to.
    var folder: URL
    /// The speech model that is already there when only the VAD model is missing; nil when a speech model has to be downloaded.
    var readyModel: URL?
    /// The models the picker offers (catalogue order) when a speech model has to be downloaded; empty otherwise.
    var choices: [WhisperModelEntry]
    /// The picker's initial choice: the model the person asked for when it is in the catalogue, else the recommended one.
    var preselected: WhisperModelEntry?
    /// The VAD model has to be downloaded as well.
    var needsVAD: Bool
    /// An already present VAD model, to hand on in the result when it is not downloaded.
    var existingVAD: URL?

    /// A speech model has to be downloaded.
    var needsModel: Bool { readyModel == nil }
}

/// What the person's model choice and the folder's contents come to.
enum WhisperProvisioningDecision: Equatable, Sendable {
    /// Everything is there: run with this speech model and, when present, this VAD model.
    case ready(model: URL, vad: URL?)
    /// Something is missing: ask, then download.
    case download(WhisperDownloadRequirement)
}

/// How a request for files ended (the consent dialog's answer).
enum WhisperProvisionOutcome: Equatable, Sendable {
    /// The files to run with. `vad` is nil when the VAD model was not fetched (declined by cancelling after the model, or not needed).
    case ready(model: URL, vad: URL?)
    /// The person closed the dialog before anything was downloaded, or stopped a running download.
    case cancelled
    /// A download failed and the person closed the dialog instead of trying again.
    case failed(WhisperDownloadError)
}

/// The decision of what a Whisper run still needs. Pure: the folder's contents are passed in.
enum WhisperProvisioning {
    /// - Parameters:
    ///   - folder: the models folder.
    ///   - files: the names and sizes of the files in it (`files(in:)` reads them).
    ///   - chosen: the model the person chose (a file in the folder, or one picked elsewhere); nil for "none chosen yet".
    ///   - chosenExists: whether a chosen file outside the folder exists.
    ///   - offerVAD: false when the VAD model must not be offered (the person declined it); a missing VAD model then does not
    ///     stop a run.
    static func decide(folder: URL, files: [WhisperFolderFile], chosen: URL?, chosenExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) },
                       offerVAD: Bool = true) -> WhisperProvisioningDecision {
        let names = Set(files.map(\.name))
        let vad = WhisperModelLayout.vadModelNames.first(where: names.contains).map { folder.appendingPathComponent($0) }
        let needsVAD = offerVAD && vad == nil

        var model: URL?
        var preselected = WhisperModelCatalog.recommended
        if let chosen {
            let inFolder = chosen.deletingLastPathComponent().standardizedFileURL.path == folder.standardizedFileURL.path
            let present = inFolder ? names.contains(chosen.lastPathComponent) : chosenExists(chosen)
            if present { model = chosen }
            else if let entry = WhisperModelCatalog.entry(forFileName: chosen.lastPathComponent), entry.kind == .speech { preselected = entry }
        } else if let best = bestModel(among: files.map(\.name).filter(WhisperModelLayout.isSpeechModelFile)) {
            model = folder.appendingPathComponent(best)
        }

        if let model {
            if !needsVAD { return .ready(model: model, vad: vad) }
            return .download(WhisperDownloadRequirement(folder: folder, readyModel: model, choices: [], preselected: nil, needsVAD: true, existingVAD: nil))
        }
        return .download(WhisperDownloadRequirement(folder: folder, readyModel: nil, choices: WhisperModelCatalog.entries, preselected: preselected,
                                                    needsVAD: needsVAD, existingVAD: vad))
    }

    /// The requirement behind 设置 › 扩展 › 下载模型…: the catalogue models that are not in the folder yet (the recommended one first
    /// when it is missing), and the VAD model when it is missing. nil when everything of the catalogue is already there.
    static func manualRequirement(folder: URL, files: [WhisperFolderFile]) -> WhisperDownloadRequirement? {
        let names = Set(files.map(\.name))
        let missing = WhisperModelCatalog.entries.filter { !names.contains($0.fileName) }
        let vad = WhisperModelLayout.vadModelNames.first(where: names.contains).map { folder.appendingPathComponent($0) }
        let needsVAD = vad == nil
        if missing.isEmpty {
            guard needsVAD, let installed = WhisperModelCatalog.entries.first(where: { names.contains($0.fileName) }) else { return nil }
            return WhisperDownloadRequirement(folder: folder, readyModel: folder.appendingPathComponent(installed.fileName), choices: [], preselected: nil,
                                              needsVAD: true, existingVAD: nil)
        }
        return WhisperDownloadRequirement(folder: folder, readyModel: nil, choices: missing, preselected: missing.first(where: \.isRecommended) ?? missing[0],
                                          needsVAD: needsVAD, existingVAD: vad)
    }

    /// The model to use when none was chosen: the first one in catalogue order, else the first file name alphabetically.
    static func bestModel(among names: [String]) -> String? {
        if let known = WhisperModelCatalog.entries.first(where: { names.contains($0.fileName) }) { return known.fileName }
        return names.sorted().first
    }

    /// The names and sizes of the regular files in a folder; empty when it does not exist.
    static func files(in folder: URL) -> [WhisperFolderFile] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
                                                                  options: [.skipsHiddenFiles])) ?? []
        return urls.compactMap { url in
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values?.isRegularFile == true else { return nil }
            return WhisperFolderFile(name: url.lastPathComponent, bytes: Int64(values?.fileSize ?? 0))
        }
    }

    /// `decide` on the real folder.
    static func decideOnDisk(folder: URL = WhisperModelLayout.defaultModelFolder, chosen: URL?, offerVAD: Bool = true) -> WhisperProvisioningDecision {
        decide(folder: folder, files: files(in: folder), chosen: chosen, offerVAD: offerVAD)
    }
}
