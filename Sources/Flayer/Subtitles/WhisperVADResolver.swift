import Darwin
import Foundation

struct WhisperVADResolver: Equatable, Sendable {
    let managedFolder: URL?
    let discoveredFolders: [URL]
    let bundledFolder: URL?

    static var current: Self {
        Self(managedFolder: WhisperModelLayout.defaultModelFolder,
             discoveredFolders: WhisperModelDiscovery.knownRoots(home: FileManager.default.homeDirectoryForCurrentUser),
             bundledFolder: ModelDataLocator.currentDirectory)
    }

    func resolve(for speechModel: URL?, selection: WhisperVADSelection = .automatic) -> URL? {
        switch selection {
        case .disabled: return nil
        case .file(let url): return WhisperModelFileValidation.isVAD(url) ? url : nil
        case .automatic: return resolve(for: speechModel, inspect: Self.model(in:allowsOtherNames:))
        }
    }

    /// Discovery can reuse its per-directory results while building the inventory.
    func resolve(for speechModel: URL?, inspect: (URL, Bool) -> URL?) -> URL? {
        let sibling = speechModel?.isFileURL == true ? speechModel?.deletingLastPathComponent() : nil
        let managed = managedFolder?.standardizedFileURL
        let discovered = discoveredFolders.map(\.standardizedFileURL)
        var visited: Set<URL> = []
        for folder in [sibling?.standardizedFileURL, managed].compactMap({ $0 }) where visited.insert(folder).inserted {
            // A file chosen outside the known roots permits checking canonical siblings,
            // without enumerating the enclosing directory.
            if let model = inspect(folder, folder == managed || discovered.contains(folder)) { return model }
        }
        var best: (url: URL, rank: Int)?
        for folder in discovered where visited.insert(folder).inserted {
            guard let model = inspect(folder, true) else { continue }
            let rank = WhisperModelLayout.vadModelNames.firstIndex(of: model.lastPathComponent) ?? Int.max
            if rank == 0 { return model }
            if best == nil || rank < (best?.rank ?? Int.max) { best = (model, rank) }
        }
        return best?.url ?? ModelDataLocator.bundledVAD(in: bundledFolder)
    }

    static func model(in folder: URL, allowsOtherNames: Bool) -> URL? {
        guard let fd = WhisperModelFileValidation.openDirectory(folder) else { return nil }
        func valid(_ name: String) -> Bool {
            WhisperModelFileValidation.openModel(directory: fd, name: name, bytes: WhisperModelFileValidation.vadBytes) != nil
        }
        if let known = WhisperModelLayout.vadModelNames.first(where: valid) {
            close(fd)
            return folder.appendingPathComponent(known)
        }
        guard allowsOtherNames, let contents = fdopendir(fd) else { close(fd); return nil }
        defer { closedir(contents) }
        var otherNames: [String] = []
        for _ in 0..<WhisperModelFileValidation.entriesPerRoot {
            guard let item = readdir(contents) else { break }
            let length = Int(item.pointee.d_namlen)
            let name = withUnsafeBytes(of: &item.pointee.d_name) { String(bytes: $0.prefix(length), encoding: .utf8) }
            if let name, name.hasPrefix("ggml-silero-"), name.hasSuffix(".bin"),
               name.count > "ggml-silero-.bin".count, !WhisperModelLayout.vadModelNames.contains(name) {
                otherNames.append(name)
            }
        }
        return otherNames.sorted().first(where: valid).map { folder.appendingPathComponent($0) }
    }
}

/// Shared checks for the discovered speech files and the VAD paths passed to whisper-cli.
enum WhisperModelFileValidation {
    static let entriesPerRoot = 4096
    static let vadBytes: ClosedRange<Int64> = 100_000...5_000_000
    /// GGML_FILE_MAGIC (0x67676d6c), stored little-endian.
    private static let ggmlMagic = Data([0x6c, 0x6d, 0x67, 0x67])
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC

    static func isVAD(_ url: URL) -> Bool {
        guard url.isFileURL, let directory = openDirectory(url.deletingLastPathComponent()) else { return false }
        defer { close(directory) }
        return openModel(directory: directory, name: url.lastPathComponent, bytes: vadBytes) != nil
    }

    static func openModel(directory: Int32, name: String, bytes: ClosedRange<Int64>) -> (handle: FileHandle, info: stat)? {
        guard let initial = regularFile(directory: directory, name: name), bytes.contains(initial.st_size) else { return nil }
        let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var opened = stat()
        guard fstat(fd, &opened) == 0, sameFile(initial, opened),
              (try? handle.read(upToCount: ggmlMagic.count)) == ggmlMagic else { return nil }
        return (handle, opened)
    }

    /// Open each component without following a symlink. Discovery roots redirected into protected folders
    /// are never scanned. Child files are opened relative to the resulting directory descriptor.
    static func openDirectory(_ folder: URL) -> Int32? {
        guard folder.isFileURL else { return nil }
        var fd = open("/", directoryFlags)
        for component in folder.noFollowPathComponents {
            guard fd >= 0 else { return nil }
            let next = openat(fd, component, directoryFlags)
            close(fd)
            fd = next
        }
        return fd >= 0 ? fd : nil
    }

    static func regularFile(directory: Int32, name: String) -> stat? {
        var info = stat()
        guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
              (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        return info
    }

    static func sameFile(_ left: stat, _ right: stat) -> Bool {
        left.st_dev == right.st_dev && left.st_ino == right.st_ino && Fingerprint(left) == Fingerprint(right)
    }

    struct Fingerprint: Equatable {
        let bytes: Int64
        let seconds: Int
        let nanoseconds: Int

        init(_ info: stat) {
            bytes = info.st_size
            seconds = info.st_mtimespec.tv_sec
            nanoseconds = info.st_mtimespec.tv_nsec
        }
    }
}
