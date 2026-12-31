import Foundation

struct CinemaVolume: Equatable, Sendable {
    let uuid: String
    let name: String
    let root: URL
}

typealias CinemaVolumeInfo = CinemaVolume
typealias SystemCinemaVolumeProbe = CinemaSystemVolumeProbe

protocol CinemaVolumeProbing: Sendable {
    func mountedVolumes() -> [CinemaVolume]
}

struct CinemaSystemVolumeProbe: CinemaVolumeProbing {
    func mountedVolumes() -> [CinemaVolume] {
        // Exclude network shares before requesting URL resource values. They have a
        // separate ownership model and a stale connection must not stall a USB scan.
        let keys: Set<URLResourceKey> = [.volumeUUIDStringKey, .volumeNameKey, .volumeIsLocalKey,
                                        .volumeIsInternalKey, .volumeIsRemovableKey, .volumeIsEjectableKey]
        let listed = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]) ?? []
        let visible = Set(listed.map(\.path))
        return NetworkShareBrowser.systemMounts().compactMap { mount in
            let root = mount.mountPoint
            guard root.path != "/", visible.contains(root.path), mount.mountSource.hasPrefix("/dev/disk"),
                  !NetworkShareBrowser.shouldListAsNetworkVolume(mount),
                  let values = try? root.resourceValues(forKeys: keys), values.volumeIsLocal == true,
                  values.volumeIsRemovable == true || values.volumeIsEjectable == true || values.volumeIsInternal == false,
                  let uuid = values.volumeUUIDString, !uuid.isEmpty else { return nil }
            return CinemaVolume(uuid: uuid, name: values.volumeName ?? root.lastPathComponent, root: root)
        }
    }
}

enum CinemaPath {
    static func identifier(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 1024 && !value.utf8.contains(0)
            && !value.contains("://") && !value.contains("?") && !value.contains("#")
            && !value.contains("\\") && !value.contains("@")
    }

    static func relative(_ value: String, allowEmpty: Bool = false) -> Bool {
        if value.isEmpty { return allowEmpty }
        guard value.utf8.count <= 8192, !value.contains("://"), !value.contains("\\"),
              !value.utf8.contains(0) else { return false }
        return value.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && $0 != "." && $0 != ".."
        }
    }

    static func localRoot(_ path: String) throws -> URL {
        guard path.hasPrefix("/"), relative(String(path.dropFirst())) else { throw CinemaError.unsafePath }
        let root = URL(fileURLWithPath: path, isDirectory: true)
        guard let parts = CatalogDisk.components(root), !parts.isEmpty else { throw CinemaError.unsafePath }
        return root
    }

    /// Reject transient addresses instead of trying to turn a signed playback URL
    /// into an identity. Provider stableSource is the only supported conversion.
    static func remote(_ url: URL, kind: CinemaSourceKind) -> Bool {
        guard url.baseURL == nil, url.absoluteString.utf8.count <= 8192,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              !parts.path.utf8.contains(0), !parts.path.contains("\\"),
              parts.path.split(separator: "/").allSatisfy({ $0 != "." && $0 != ".." }) else { return false }
        switch kind {
        case .webDAV, .quarkFS: return scheme == "https" || scheme == "http"
        case .oneDrive: return scheme == CloudService.oneDrive.urlScheme
        case .googleDrive: return scheme == CloudService.googleDrive.urlScheme
        default: return false
        }
    }

    static func contains(_ url: URL, in root: URL, kind: CinemaSourceKind) -> Bool {
        guard remote(url, kind: kind), remote(root, kind: kind),
              url.scheme?.lowercased() == root.scheme?.lowercased(),
              url.host?.lowercased() == root.host?.lowercased(), url.port == root.port else { return false }
        // CloudDriveAddress paths are opaque item IDs, not filesystem subtrees.
        if kind == .oneDrive || kind == .googleDrive { return true }
        return url.path.split(separator: "/").starts(with: root.path.split(separator: "/"))
    }

    static func validate(_ source: CinemaSource) throws {
        guard identifier(source.id), CinemaMetadata.text(source.name) == source.name,
              source.shareID.map(identifier) ?? true,
              source.itemID.map(identifier) ?? true,
              source.volumeName.map({ CinemaMetadata.text($0) == $0 }) ?? true else {
            throw CinemaError.invalidSource
        }
        switch source.kind {
        case .localFolder, .mountedShare:
            _ = try localRoot(source.path)
        case .removableVolume:
            guard let uuid = source.volumeUUID, identifier(uuid),
                  relative(source.path, allowEmpty: true) else { throw CinemaError.unsafePath }
        default:
            guard source.shareID != nil else { throw CinemaError.invalidSource }
            if !source.path.isEmpty {
                guard let url = URL(string: source.path), remote(url, kind: source.kind) else {
                    throw CinemaError.unsafePath
                }
            }
        }
        if source.kind != .removableVolume && source.volumeUUID != nil { throw CinemaError.invalidSource }
    }
}

struct CinemaVolumeResolver: Sendable {
    private let probe: any CinemaVolumeProbing
    private let networkMounts: @Sendable () -> [URL]
    init(probe: any CinemaVolumeProbing = CinemaSystemVolumeProbe(),
         mountedShares: @escaping @Sendable () -> [URL] = { NetworkShareBrowser.mountedNetworkVolumes() }) {
        self.probe = probe
        self.networkMounts = mountedShares
    }

    func source(for folder: URL) throws -> CinemaSource {
        guard let parts = CatalogDisk.components(folder), !parts.isEmpty, CatalogDisk.isDirectory(folder) else {
            throw CinemaError.unsafePath
        }
        let volumes = probe.mountedVolumes().compactMap { volume -> (CinemaVolume, Int)? in
            guard let base = CatalogDisk.components(volume.root), !base.isEmpty, parts.starts(with: base) else { return nil }
            return (volume, base.count)
        }
        if let (volume, depth) = volumes.max(by: { $0.1 < $1.1 }) {
            let path = parts.dropFirst(depth).joined(separator: "/")
            let source = CinemaSource(id: CinemaMetadata.key("usb", volume.uuid.lowercased(), path),
                                      kind: .removableVolume, name: folder.lastPathComponent, path: path,
                                      volumeUUID: volume.uuid, volumeName: volume.name)
            try CinemaPath.validate(source)
            return source
        }
        let network = Self.isMountedShare(folder, among: networkMounts())
        if !network, let values = try? folder.resourceValues(forKeys: [.volumeIsEjectableKey, .volumeIsRemovableKey, .volumeIsInternalKey]),
           values.volumeIsRemovable == true || values.volumeIsEjectable == true || values.volumeIsInternal == false {
            // An unidentifiable USB disk must not degrade to a path-based source.
            throw CinemaError.invalidSource
        }
        let kind: CinemaSourceKind = network ? .mountedShare : .localFolder
        let source = CinemaSource(id: CinemaMetadata.key(kind.rawValue, folder.path), kind: kind,
                                  name: folder.lastPathComponent, path: folder.path)
        try CinemaPath.validate(source)
        return source
    }

    static func isMountedShare(_ folder: URL, among mounts: [URL]) -> Bool {
        guard let selected = CatalogDisk.components(folder) else { return false }
        return mounts.contains { root in
            guard let parts = CatalogDisk.components(root), !parts.isEmpty else { return false }
            return selected.starts(with: parts)
        }
    }

    func resolve(_ source: CinemaSource) throws -> URL {
        try resolve(source, volumes: source.kind == .removableVolume ? probe.mountedVolumes() : [])
    }

    // One kernel probe per catalogue refresh even when several sources share a disk.
    func mountedVolumes() -> [CinemaVolume] { probe.mountedVolumes() }

    func resolve(_ source: CinemaSource, volumes: [CinemaVolume]) throws -> URL {
        try CinemaPath.validate(source)
        switch source.kind {
        case .localFolder, .mountedShare:
            return try CinemaPath.localRoot(source.path)
        case .removableVolume:
            let matches = volumes.filter { $0.uuid.caseInsensitiveCompare(source.volumeUUID ?? "") == .orderedSame }
            guard matches.count == 1, let volume = matches.first,
                  let base = CatalogDisk.components(volume.root), !base.isEmpty else {
                throw CinemaError.offlineVolume(volumeName: source.volumeName ?? source.name)
            }
            return source.path.split(separator: "/").reduce(volume.root) {
                $0.appendingPathComponent(String($1), isDirectory: true)
            }
        default:
            guard let url = URL(string: source.path), CinemaPath.remote(url, kind: source.kind) else {
                throw CinemaError.invalidSource
            }
            return url
        }
    }

    /// Resolving an action re-probes the disk by UUID. A previous mount path is
    /// useful for looking up library history, never for choosing a file to play.
    func resolve(_ entry: CinemaEntry, in source: CinemaSource, mountedShares: [URL]? = nil) throws -> URL {
        try CinemaPath.validate(source)
        guard source.id == entry.sourceID, CinemaPath.relative(entry.relativePath) else { throw CinemaError.invalidEntry }
        if source.kind.isRemote {
            guard source.isOnline, let url = entry.stableURL, CinemaPath.remote(url, kind: source.kind) else {
                throw CinemaError.sourceUnavailable
            }
            if !source.path.isEmpty {
                let root = try resolve(source)
                guard CinemaPath.contains(url, in: root, kind: source.kind) else { throw CinemaError.unsafePath }
            }
            return url
        }
        let folder = try resolve(source)
        if source.kind == .mountedShare,
           !Self.isMountedShare(folder, among: mountedShares ?? networkMounts()) {
            throw CinemaError.sourceUnavailable
        }
        let url = folder.appendingPathComponent(entry.relativePath, isDirectory: false)
        guard CatalogDisk.isVideo(url), CatalogDisk.isRegular(url, root: folder) else { throw CinemaError.sourceUnavailable }
        return url
    }
}
