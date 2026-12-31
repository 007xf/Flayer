import Foundation

/// Where each saved share lies on this Mac when it is mounted. The library knows the films of a share by that address, so the tile of the share can
/// show them before anybody has connected it. Pure: what is mounted is handed in.
struct DriveShareFolders: Equatable {
    /// The folder each share opened at last, known until the application ends.
    private(set) var folders: [UUID: URL]

    init(_ folders: [UUID: URL] = [:]) { self.folders = folders }

    /// Two servers may have a share of one name, and each is mounted at the same place when the other is not. The films there belong to the one that
    /// was there last: no picture is better than the other's. Several folders of one share are `saved` side by side.
    mutating func opened(_ share: FlayerSMBShare, at folder: URL, mount: URL, among saved: [FlayerSMBShare]) {
        func scope(_ share: FlayerSMBShare) -> String { NetFSShareMounter.shareScope(share.url, guest: share.guest) }
        let same = Set(saved.filter { scope($0) == scope(share) }.map(\.id))
        folders = folders.filter { same.contains($0.key) || !Self.isInside($0.value, mount) }
        folders[share.id] = folder
    }

    mutating func keepOnly(_ ids: Set<UUID>) { folders = folders.filter { ids.contains($0.key) } }

    /// A share that is mounted already (by the Finder) is known by its address. One that is not keeps the folder it had, unless something else is
    /// mounted there now. `connected`: the shares this browser has mounted itself.
    func roots(of shares: [FlayerSMBShare], connected: Set<UUID>, mounts: [NetworkShareBrowser.MountedVolumeInfo]) -> [UUID: URL] {
        var roots: [UUID: URL] = [:]
        for share in shares {
            let known = folders[share.id]
            if connected.contains(share.id) {
                // It may have been ejected since, and something else be mounted there. Who signed in does not count: another name may have been given
                // when it was connected, and it is this place that the browser opens.
                if let known, mounts.allSatisfy({ !Self.holds($0, known) || Self.isSameShare($0, share) }) { roots[share.id] = known }
            } else if let mount = mounts.first(where: { Self.isMount($0, of: share, openedAt: known) })?.mountPoint {
                if let known, Self.isInside(known, mount) { roots[share.id] = known; continue }
                roots[share.id] = share.url.pathComponents.filter { $0 != "/" }.dropFirst().reduce(mount) { $0.appendingPathComponent($1, isDirectory: true) }
            } else if let known, !mounts.contains(where: { Self.holds($0, known) }) {
                roots[share.id] = known
            }
        }
        return roots
    }

    private static func isInside(_ folder: URL, _ mount: URL) -> Bool {
        folder.standardizedFileURL.pathComponents.starts(with: mount.standardizedFileURL.pathComponents)
    }

    /// Everything lies on the disk of the system.
    private static func holds(_ mount: NetworkShareBrowser.MountedVolumeInfo, _ folder: URL) -> Bool {
        mount.mountPoint.path != "/" && isInside(folder, mount.mountPoint)
    }

    /// The kernel names a mounted share `//user@host/share`. A server may show each account other files under one name, so who signed in counts as it
    /// does for the mounter. A share that names nobody cannot tell: there it has to be the place where it was opened itself.
    static func isMount(_ mount: NetworkShareBrowser.MountedVolumeInfo, of share: FlayerSMBShare, openedAt known: URL?) -> Bool {
        guard isSameShare(mount, share), let source = source(of: mount) else { return false }
        if NetFSShareMounter.matches(source, request: share.url, guest: share.guest) { return true }
        guard !share.guest, share.url.user?.isEmpty ?? true, let known else { return false }
        return holds(mount, known)
    }

    /// The same share of the same server, whoever signed in.
    private static func isSameShare(_ mount: NetworkShareBrowser.MountedVolumeInfo, _ share: FlayerSMBShare) -> Bool {
        source(of: mount).map { NetFSShareMounter.shareScope($0, guest: true) == NetFSShareMounter.shareScope(share.url, guest: true) } ?? false
    }

    private static func source(of mount: NetworkShareBrowser.MountedVolumeInfo) -> URL? {
        mount.fileSystemType.lowercased() == "smbfs" ? URL(string: "smb:" + mount.mountSource) : nil
    }
}
