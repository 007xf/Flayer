import Foundation

/// What the single 打开… panel opens, decided from what was chosen in it.
enum FlayerOpenPlan: Equatable {
    case nothing
    /// Only files: opened as 打开文件 does.
    case files([URL])
    /// Exactly one folder: opened as 打开文件夹 does.
    case folder(URL)
    /// Several folders, or files and folders: one queue, in the panel's order.
    case queue([Entry])

    enum Entry: Equatable {
        case file(URL)
        case folder(URL)
    }

    /// Pure: `isFolder` is the panel's own answer (a chosen folder's URL has a trailing slash), no disk access.
    static func make(from urls: [URL], isFolder: (URL) -> Bool = { $0.hasDirectoryPath }) -> FlayerOpenPlan {
        guard !urls.isEmpty else { return .nothing }
        let entries = urls.map { isFolder($0) ? Entry.folder($0) : Entry.file($0) }
        let folders = entries.compactMap { entry -> URL? in if case .folder(let url) = entry { return url } else { return nil } }
        if folders.isEmpty { return .files(urls) }
        if folders.count == 1, urls.count == 1 { return .folder(folders[0]) }
        return .queue(entries)
    }

    /// The queue's files: a file stands for itself, a folder for its media files (`list` runs off the main actor).
    static func flatten(_ entries: [Entry], list: (URL) -> [URL]) -> [URL] {
        entries.flatMap { entry -> [URL] in
            switch entry {
            case .file(let url): return [url]
            case .folder(let url): return list(url)
            }
        }
    }
}
