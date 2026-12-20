import Darwin
import Foundation

/// One immutable owner identity per invocation. Never guess the owner of legacy UUID-only directories.
enum LiveHelperWorkspace {
    enum Kind: String, CaseIterable {
        case helper = "flayer-helper-"
        case live = "flayer-live-"
        case streamGet = "flayer-streamget-"
        case browserImport = "flayer-browser-import-"
    }

    static func create(_ kind: Kind, in root: URL = FileManager.default.temporaryDirectory) throws -> URL {
        let url = root.appendingPathComponent(kind.rawValue + String(getpid()) + "-" + UUID().uuidString, isDirectory: true)
        // mkdir is exclusive; never adopt an existing path or follow a pre-existing final symlink.
        guard mkdir(url.path, 0o700) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return url
    }

    static func isPrivateDirectory(_ url: URL) -> Bool {
        var info = stat()
        return url.isFileURL && lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
            && info.st_uid == getuid() && info.st_mode & 0o777 == 0o700
    }

    static func sweep(in root: URL, isProcessAlive: (pid_t) -> Bool) {
        let files = FileManager.default
        guard let children = try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        for child in children {
            let name = child.lastPathComponent
            guard let kind = Kind.allCases.first(where: { name.hasPrefix($0.rawValue) }) else { continue }
            let parts = name.dropFirst(kind.rawValue.count).split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, let pid = pid_t(parts[0]), pid > 0, String(pid) == String(parts[0]),
                  parts[1].count == 36, UUID(uuidString: String(parts[1])) != nil else { continue }
            var info = stat()
            guard lstat(child.path, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFDIR,
                  !isProcessAlive(pid) else { continue }
            // A reused PID conservatively leaves this directory for another launch. Legacy, foreign,
            // symbolic or unexpected entries are not touched; no broad prefix or age-based deletion.
            try? files.removeItem(at: child)
        }
    }
}
