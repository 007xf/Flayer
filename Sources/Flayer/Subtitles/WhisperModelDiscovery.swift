import Darwin
import Foundation

struct WhisperAvailableModel: Identifiable, Equatable, Sendable {
    enum Source: Equatable, Sendable {
        case flayer
        case discovered(folder: URL)
    }

    enum Verification: Equatable, Sendable {
        case verified
        case unverified
    }

    let url: URL
    let bytes: Int64
    let source: Source
    let entry: WhisperModelEntry?
    let vadURL: URL?

    var id: URL { url }
    var displayName: String { entry?.displayName ?? url.lastPathComponent }
    var sizeText: String { WhisperModelCatalog.sizeText(bytes) }
    var verification: Verification { entry == nil ? .unverified : .verified }
    var verificationText: String { verification == .verified ? FL("已验证") : FL("未验证") }
    var sourceText: String {
        switch source {
        case .flayer: return FL("Flayer 模型文件夹")
        case .discovered(let folder): return FL("发现于 \(verbatim: Self.displayPath(folder, home: FileManager.default.homeDirectoryForCurrentUser))")
        }
    }

    /// The folder with the home directory written as "~", so that two folders with the same name can be told apart.
    static func displayPath(_ folder: URL, home: URL) -> String {
        let path = folder.standardizedFileURL.path, root = home.standardizedFileURL.path
        if path == root { return "~" }
        return path.hasPrefix(root + "/") ? "~" + path.dropFirst(root.count) : path
    }
}

struct WhisperModelInventory: Equatable, Sendable {
    let modelFolder: URL
    let models: [WhisperAvailableModel]
    let vadResolver: WhisperVADResolver
    let availableAddOns: [WhisperModelEntry]
    private let availableVAD: URL?

    init(modelFolder: URL, models: [WhisperAvailableModel], availableVAD: URL? = nil,
         availableAddOns: [WhisperModelEntry] = [], vadResolver: WhisperVADResolver? = nil) {
        self.modelFolder = modelFolder
        self.models = models
        self.availableVAD = availableVAD
        self.availableAddOns = availableAddOns
        self.vadResolver = vadResolver ?? WhisperVADResolver(managedFolder: modelFolder, discoveredFolders: [], bundledFolder: nil)
    }

    func selected(remembered: URL?) -> WhisperAvailableModel? {
        if let path = remembered?.standardizedFileURL.path,
           let model = models.first(where: { $0.url.standardizedFileURL.path == path }) {
            return model
        }
        return models.first
    }

    func provisioning(selected: WhisperAvailableModel?, offerVAD: Bool = true) -> WhisperProvisioningDecision {
        let vad = vadResolver.resolve(for: selected?.url)
        let needsVAD = offerVAD && vad == nil
        if let selected, !needsVAD { return .ready(model: selected.url, vad: vad) }
        return .download(WhisperDownloadRequirement(
            folder: modelFolder, readyModel: selected?.url,
            choices: selected == nil ? WhisperModelCatalog.firstRunChoices : [],
            preselected: selected == nil ? WhisperModelCatalog.recommended : nil,
            needsVAD: needsVAD, existingVAD: vad
        ))
    }

    /// The explicit download action offers catalogue files that still lack a verified copy at their managed path.
    func downloadRequirement() -> WhisperDownloadRequirement? {
        let installed = models.filter { $0.source == .flayer && $0.entry?.fileName == $0.url.lastPathComponent }
        let files = installed.map { WhisperFolderFile(name: $0.url.lastPathComponent, bytes: $0.bytes) }
        return WhisperProvisioning.manualRequirement(folder: modelFolder, files: files, existingVAD: availableVAD)
    }

    /// An explicit add-on download for users who already have a speech model. The speech model the person has
    /// selected stays the ready model; the first-ranked model is used only when none is selected or it is gone.
    func downloadRequirement(forAddOn entry: WhisperModelEntry, selected: URL? = nil) -> WhisperDownloadRequirement? {
        let chosen = selected.flatMap { selected in models.first { $0.url == selected } }
        guard availableAddOns.contains(entry), let model = chosen ?? models.first,
              !WhisperModelFileValidation.isVAD(modelFolder.appendingPathComponent(entry.fileName)) else { return nil }
        return WhisperDownloadRequirement(folder: modelFolder, readyModel: model.url, choices: [], preselected: nil,
                                          needsVAD: true, existingVAD: nil, vadEntry: entry)
    }
}

/// Audits a bounded set of local directories using only read descriptors. The actor serializes refreshes and caches
/// hashes for this process. It runs on its own executor even when the transcription panel calls it from the main actor.
actor WhisperModelDiscovery {
    typealias Digest = @Sendable (FileHandle, () -> Bool) throws -> String

    static let shared = WhisperModelDiscovery(modelFolder: WhisperModelLayout.defaultModelFolder,
                                               roots: knownRoots(home: FileManager.default.homeDirectoryForCurrentUser),
                                               modelDataFolder: ModelDataLocator.currentDirectory)

    private static let rootPaths = [
        // watch-cli's private model directory under the home directory.
        ".watch-cli/models",
        // whisper.cpp models in the user's XDG cache.
        ".cache/whisper.cpp",
        // Shared Whisper cache where users also keep ggml conversions.
        ".cache/whisper",
        // A whisper.cpp source checkout under the home directory.
        "whisper.cpp/models",
        // Homebrew's share/whisper.cpp is a symlink into the Cellar, which discovery never follows, so it is not listed.
        // macOS cache used by Whisper tools under the home directory.
        "Library/Caches/whisper",
    ]

    static func knownRoots(home: URL) -> [URL] {
        rootPaths.map { path in
            path.hasPrefix("/") ? URL(fileURLWithPath: path, isDirectory: true) : home.appendingPathComponent(path, isDirectory: true)
        }
    }

    let modelFolder: URL
    private let roots: [URL]
    private let vadResolver: WhisperVADResolver
    private let catalogue: [WhisperModelEntry]
    private let digest: Digest
    private var digests: [URL: CachedDigest] = [:]

    /// The smallest distributed quantizations are several MiB, and full precision large models are several GiB.
    private static let speechModelBytes: ClosedRange<Int64> = (1 << 20)...(8 << 30)

    init(modelFolder: URL, roots: [URL], modelDataFolder: URL? = nil, catalogue: [WhisperModelEntry] = WhisperModelCatalog.entries,
         digest: @escaping Digest = { try WhisperModelDownloader.sha256Hex(reading: $0, shouldContinue: $1) }) {
        self.modelFolder = modelFolder.standardizedFileURL
        self.roots = roots.map(\.standardizedFileURL)
        vadResolver = WhisperVADResolver(managedFolder: self.modelFolder, discoveredFolders: self.roots, bundledFolder: modelDataFolder)
        self.catalogue = catalogue
        self.digest = digest
    }

    /// `including` is a file explicitly selected by the person in an open panel. A remembered path is used only to
    /// select an inventory entry. It must not be passed here on launch because it can be in a TCC-protected directory.
    func refresh(including: URL? = nil) throws -> WhisperModelInventory {
        var models = try scan(modelFolder, source: .flayer)
        var visited = Set([modelFolder])
        for folder in roots where visited.insert(folder).inserted {
            models += try scan(folder, source: .discovered(folder: folder))
        }
        if let url = including?.standardizedFileURL, url.isFileURL,
           !models.contains(where: { $0.url == url }), WhisperModelLayout.isSpeechModelFile(url.lastPathComponent) {
            // Look only at the selected file. A file selection does not give consent to enumerate its parent folder.
            let parent = url.deletingLastPathComponent()
            let source: WhisperAvailableModel.Source = parent.path == modelFolder.path ? .flayer : .discovered(folder: parent)
            if let candidate = try speechModel(at: url, directory: AT_FDCWD, name: url.path, source: source) {
                models.append(candidate)
            }
        }
        try Task.checkCancellation()
        let present = Set(models.map(\.url))
        digests = digests.filter { present.contains($0.key) }
        var vadByFolder: [URL: URL?] = [:]
        func vad(in folder: URL, allowsOtherNames: Bool) -> URL? {
            if let cached = vadByFolder[folder] { return cached }
            let found = WhisperVADResolver.model(in: folder, allowsOtherNames: allowsOtherNames)
            vadByFolder[folder] = .some(found)
            return found
        }
        let resolved = models.map { model in
            WhisperAvailableModel(url: model.url, bytes: model.bytes, source: model.source, entry: model.entry,
                                  vadURL: vadResolver.resolve(for: model.url, inspect: vad))
        }
        let availableVAD = vadResolver.resolve(for: nil, inspect: vad)
        let availableAddOns = WhisperModelCatalog.vadEntries.filter {
            !WhisperModelFileValidation.isVAD(modelFolder.appendingPathComponent($0.fileName))
        }
        try Task.checkCancellation()
        return WhisperModelInventory(modelFolder: modelFolder, models: resolved.sorted(by: ranksBefore),
                                     availableVAD: availableVAD, availableAddOns: availableAddOns, vadResolver: vadResolver)
    }

    private func scan(_ folder: URL, source: WhisperAvailableModel.Source) throws -> [WhisperAvailableModel] {
        try Task.checkCancellation()
        guard let fd = WhisperModelFileValidation.openDirectory(folder) else { return [] }
        guard let contents = fdopendir(fd) else { close(fd); return [] }
        defer { closedir(contents) }

        var names: [String] = []
        for _ in 0..<WhisperModelFileValidation.entriesPerRoot {
            try Task.checkCancellation()
            guard let item = readdir(contents) else { break }
            let length = Int(item.pointee.d_namlen)
            let name = withUnsafeBytes(of: &item.pointee.d_name) { String(bytes: $0.prefix(length), encoding: .utf8) }
            if let name, Self.isSpeechCandidate(name) { names.append(name) }
        }

        return try names.compactMap { name in
            try speechModel(at: folder.appendingPathComponent(name), directory: fd, name: name, source: source)
        }
    }

    private func speechModel(at url: URL, directory: Int32, name: String,
                             source: WhisperAvailableModel.Source) throws -> WhisperAvailableModel? {
        try Task.checkCancellation()
        guard let (handle, opened) = WhisperModelFileValidation.openModel(directory: directory, name: name,
                                                                         bytes: Self.speechModelBytes) else { return nil }
        defer { try? handle.close() }

        let fingerprint = WhisperModelFileValidation.Fingerprint(opened)
        let matchingSize = catalogue.filter { $0.kind == .speech && $0.bytes == fingerprint.bytes }
        var entry: WhisperModelEntry?
        if !matchingSize.isEmpty {
            let hash: String
            if let cached = digests[url], cached.fingerprint == fingerprint {
                hash = cached.sha256
            } else {
                do {
                    try handle.seek(toOffset: 0)
                    hash = try digest(handle, { !Task.isCancelled })
                } catch {
                    try Task.checkCancellation()
                    return nil
                }
            }
            try Task.checkCancellation()
            guard let current = WhisperModelFileValidation.regularFile(directory: directory, name: name),
                  WhisperModelFileValidation.sameFile(opened, current) else { return nil }
            digests[url] = CachedDigest(fingerprint: fingerprint, sha256: hash)
            entry = matchingSize.first { $0.sha256.lowercased() == hash }
        }
        return WhisperAvailableModel(url: url, bytes: fingerprint.bytes, source: source, entry: entry, vadURL: nil)
    }

    private func ranksBefore(_ left: WhisperAvailableModel, _ right: WhisperAvailableModel) -> Bool {
        let leftRank = catalogue.firstIndex { $0.id == left.entry?.id } ?? Int.max
        let rightRank = catalogue.firstIndex { $0.id == right.entry?.id } ?? Int.max
        if leftRank != rightRank { return leftRank < rightRank }
        if (left.source == .flayer) != (right.source == .flayer) { return left.source == .flayer }
        if left.url.lastPathComponent != right.url.lastPathComponent { return left.url.lastPathComponent < right.url.lastPathComponent }
        return left.url.path < right.url.path
    }

    private static func isSpeechCandidate(_ name: String) -> Bool {
        name.hasPrefix("ggml-") && name.count > "ggml-.bin".count && WhisperModelLayout.isSpeechModelFile(name)
    }

    private struct CachedDigest {
        let fingerprint: WhisperModelFileValidation.Fingerprint
        let sha256: String
    }
}
