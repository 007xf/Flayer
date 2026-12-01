import Foundation

/// Which model files a transcription is using right now, so that Settings refuses to delete them. `WhisperCLITranscriber` registers
/// its speech model and VAD model for the length of a run.
final class WhisperModelUsage: @unchecked Sendable {
    static let shared = WhisperModelUsage()

    struct Token: Sendable { fileprivate let paths: [String] }

    private let lock = NSLock()
    private var counts: [String: Int] = [:]

    func begin(_ urls: [URL]) -> Token {
        let paths = urls.map { $0.standardizedFileURL.path }
        lock.lock(); defer { lock.unlock() }
        for path in paths { counts[path, default: 0] += 1 }
        return Token(paths: paths)
    }

    func end(_ token: Token) {
        lock.lock(); defer { lock.unlock() }
        for path in token.paths {
            let remaining = (counts[path] ?? 0) - 1
            if remaining > 0 { counts[path] = remaining } else { counts.removeValue(forKey: path) }
        }
    }

    func isInUse(_ url: URL) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return (counts[url.standardizedFileURL.path] ?? 0) > 0
    }
}

/// The `.partial` files a download leaves when the application ends while a finished transfer is being verified. The list does not
/// show them, so Settings removes the stale ones when it opens: a partial file is stale when nothing has written to it for
/// `minimumAge` (a download that is verifying right now touches its file within seconds).
enum WhisperPartialFiles {
    /// An hour: far longer than the verification of the largest model takes.
    static let minimumAge: TimeInterval = 3600

    /// Removes the stale `*.partial` files of `folder`; returns how many it removed.
    @discardableResult
    static func removeStale(in folder: URL, minimumAge: TimeInterval = WhisperPartialFiles.minimumAge, now: Date = Date()) -> Int {
        let manager = FileManager.default
        guard let names = try? manager.contentsOfDirectory(atPath: folder.path) else { return 0 }
        var removed = 0
        for name in names where name.hasSuffix(".partial") && !name.hasPrefix(".") {
            let url = folder.appendingPathComponent(name)
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]), values.isRegularFile == true,
                  let modified = values.contentModificationDate, now.timeIntervalSince(modified) >= minimumAge else { continue }
            if (try? manager.removeItem(at: url)) != nil { removed += 1 }
        }
        return removed
    }
}

/// A model file in the models folder, as the 已下载模型 list shows it.
struct WhisperInstalledModel: Identifiable, Equatable {
    let url: URL
    let bytes: Int64
    /// The catalogue entry of this file name; nil for a file the person put there.
    let entry: WhisperModelEntry?
    let isVAD: Bool

    var id: String { url.lastPathComponent }
    var fileName: String { url.lastPathComponent }
    /// The catalogue's name when the file is known, "语音检测模型" for a VAD file, else the file name.
    var displayName: String {
        if let entry { return entry.displayName }
        return isVAD && WhisperModelLayout.vadModelNames.contains(fileName) ? WhisperModelCatalog.vad.displayName : fileName
    }
    var isRecommended: Bool { entry?.isRecommended ?? false }
    var sizeText: String { WhisperModelCatalog.sizeText(bytes) }
    /// A catalogue file can be downloaded again after it is deleted.
    var isInCatalogue: Bool { entry != nil }
}

enum WhisperModelListing {
    /// The files of a folder as list rows: the catalogue's speech models in catalogue order, then the person's own speech models by
    /// file name, then the VAD files (the official one first). Partial downloads and other files are not listed.
    static func rows(folder: URL, files: [WhisperFolderFile]) -> [WhisperInstalledModel] {
        func row(_ file: WhisperFolderFile) -> WhisperInstalledModel {
            WhisperInstalledModel(url: folder.appendingPathComponent(file.name), bytes: file.bytes,
                                  entry: WhisperModelCatalog.entry(forFileName: file.name), isVAD: WhisperModelLayout.isVADModelFile(file.name))
        }
        let speech = files.filter { WhisperModelLayout.isSpeechModelFile($0.name) }.map(row)
        let vad = files.filter { $0.name.hasSuffix(".bin") && WhisperModelLayout.isVADModelFile($0.name) }.map(row)
        func ranked(_ rows: [WhisperInstalledModel]) -> [WhisperInstalledModel] {
            rows.sorted { lhs, rhs in
                let l = WhisperModelCatalog.order(ofFileName: lhs.fileName), r = WhisperModelCatalog.order(ofFileName: rhs.fileName)
                switch (l, r) {
                case let (l?, r?): return l < r
                case (.some, nil): return true
                case (nil, .some): return false
                case (nil, nil): return lhs.fileName.localizedStandardCompare(rhs.fileName) == .orderedAscending
                }
            }
        }
        return ranked(speech) + ranked(vad)
    }
}

/// The list behind 设置 › 扩展 › 已下载模型. No window: the rows, the delete rule (refused while a transcription uses the file) and
/// the messages are plain state.
@MainActor
final class WhisperModelListModel: ObservableObject {
    enum DeleteResult: Equatable {
        case deleted
        /// A transcription is using this file.
        case inUse
        case failed
    }

    @Published private(set) var rows: [WhisperInstalledModel] = []
    /// The models the search found on this Mac (the same list the transcription panel shows). Flayer's own copies are in `rows` too.
    @Published private(set) var inventory: WhisperModelInventory?
    @Published private(set) var isSearching = false
    @Published var message: String?
    /// The settings page searches the known folders when it appears; a snapshot or a test turns that off and injects the result.
    var searchesOnAppear = true
    let folder: URL
    private let usage: WhisperModelUsage
    private let listFiles: (URL) -> [WhisperFolderFile]
    private let removeFile: (URL) throws -> Void
    /// The search of the known folders; a test hands in one over a temporary folder so that nothing outside it is read.
    private let discovery: WhisperModelDiscovery

    init(folder: URL = WhisperModelLayout.defaultModelFolder, usage: WhisperModelUsage = .shared,
         discovery: WhisperModelDiscovery = .shared,
         listFiles: @escaping (URL) -> [WhisperFolderFile] = { WhisperProvisioning.files(in: $0) },
         removeFile: @escaping (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }) {
        self.folder = folder
        self.discovery = discovery
        self.usage = usage
        self.listFiles = listFiles
        self.removeFile = removeFile
        refresh()
    }

    func refresh() { rows = WhisperModelListing.rows(folder: folder, files: listFiles(folder)) }

    /// Models found outside Flayer's folder: usable in place, never deleted from here.
    var discovered: [WhisperAvailableModel] {
        (inventory?.models ?? []).filter { if case .discovered = $0.source { return true } else { return false } }
    }

    /// The search result of a file in Flayer's folder (verified by its hash), for the badge of its row.
    func available(_ row: WhisperInstalledModel) -> WhisperAvailableModel? {
        inventory?.models.first { $0.url.standardizedFileURL == row.url.standardizedFileURL }
    }

    func apply(_ inventory: WhisperModelInventory) { self.inventory = inventory }

    /// Searches the known folders (the panel's search); nothing is deleted or moved.
    func search() async {
        isSearching = true
        defer { isSearching = false }
        if let found = try? await discovery.refresh() { inventory = found }
    }

    func isInUse(_ row: WhisperInstalledModel) -> Bool { usage.isInUse(row.url) }

    /// Deletes the file after the person confirmed. Refused (nothing is touched) while a transcription uses it.
    @discardableResult
    func delete(_ row: WhisperInstalledModel) -> DeleteResult {
        guard !usage.isInUse(row.url) else {
            message = FL("这个模型正在用于转写，请等转写结束后再删除。")
            return .inUse
        }
        do {
            try removeFile(row.url)
            message = nil
            refresh()
            return .deleted
        } catch {
            message = FL("无法删除这个文件。")
            refresh()
            return .failed
        }
    }
}
