import Darwin
import Foundation

/// One non-refreshing kernel mount table per file open. A local alias can change
/// the spelling on either side of the comparison. Never resolve a mount leaf by
/// probing it, even if it is a different spelling of a known, disconnected share.
enum MountedShareReadMeter {
    private enum Kind: Hashable { case remote, local, barrier }
    private struct Row: Hashable { let parts: [String]; let kind: Kind }
    private enum Walk { case local([String]), membership(Bool), unknown }
    private static let diskTypes: Set<String> = ["apfs", "hfs", "ufs", "exfat", "msdos"]

    static func contains(_ url: URL, mounts: [NetworkShareBrowser.MountedVolumeInfo],
                         willReadLocalLink: ((String) -> Void)? = nil) -> Bool {
        guard url.isFileURL, url.host == nil || url.host == "" || url.host?.lowercased() == "localhost",
              !url.path(percentEncoded: true).lowercased().contains("%2f"),
              url.path.hasPrefix("/"), !url.path.contains("\0") else { return false }
        var dataRoots = Set<[String]>()
        let listed: [Row] = mounts.compactMap { mount in
            let path = mount.mountPoint.path
            guard path.hasPrefix("/") else { return nil }
            let parts = path.split(separator: "/").map(String.init)
            guard !parts.contains("."), !parts.contains("..") else { return nil }
            if mount.extendedFlags & UInt32(MNT_EXT_ROOT_DATA_VOL) != 0 { dataRoots.insert(parts) }
            let kind: Kind
            if NetworkShareBrowser.shouldListAsNetworkVolume(mount, mountPath: path) { kind = .remote }
            else if diskTypes.contains(mount.fileSystemType.lowercased()),
                    mount.flags & UInt32(MNT_AUTOMOUNTED) == 0,
                    mount.extendedFlags & UInt32(MNT_EXT_ROOT_DATA_VOL) == 0 { kind = .local }
            else { kind = .barrier }
            return Row(parts: parts, kind: kind)
        }
        guard listed.contains(where: { $0.kind == .remote }) else { return false }
        var rows = Set(listed), prepared = Set<Row>(), uncertainInner = Set<Row>(), exceeded = false
        var aliases = [[String]: [String]]()
        let riskyLeaves = Set(listed.filter { $0.kind != .local }.compactMap { $0.parts.last })
        func same(_ a: String, _ b: String) -> Bool { a.caseInsensitiveCompare(b) == .orderedSame }
        func kind(_ parts: [String]) -> (Kind?, Int) {
            var result: Kind?, depth = -1
            for row in rows where row.parts.count >= depth && parts.starts(with: row.parts) {
                if row.parts.count > depth { result = row.kind; depth = row.parts.count }
                else if result != row.kind { result = .barrier }
            }
            return (result, depth)
        }
        func overlaps(_ a: [String], _ b: [String]) -> Bool {
            zip(a, b).allSatisfy { same($0, $1) }
        }
        // The kernel can list root namespace mounts under the APFS Data
        // volume (notably /System/Volumes/Data/home, map auto_home). The
        // flag does not license walking that volume. For an already attested
        // remote path, a Data-root child can only be relevant if its physical
        // spelling or its root-level mirror overlaps this remote mount spelling.
        func unrelatedDataRootChild(_ row: Row, within pending: [String]) -> Bool {
            let (membership, depth) = kind(pending)
            guard membership == .remote, depth >= 0, row.kind != .remote, let leaf = row.parts.last,
                  dataRoots.contains(Array(row.parts.dropLast())) else { return false }
            let chosenRoot = Array(pending.prefix(depth))
            guard let physicalRoot = knownSpelling(chosenRoot) else { return false }
            // Consider only this deepest attested share and its proven twins,
            // not another share elsewhere (which may live under /home).
            let roots = Set([chosenRoot, physicalRoot] + rows.filter { $0.kind == .remote && knownSpelling($0.parts) == physicalRoot }.map(\.parts))
            let spellings = [row.parts, [leaf]]
            for root in roots {
                var remoteSpellings = [root]
                for data in dataRoots {
                    if root.count > data.count,
                       zip(root.prefix(data.count), data).allSatisfy({ same($0, $1) }) {
                        remoteSpellings.append(Array(root.dropFirst(data.count)))
                    } else { remoteSpellings.append(data + root) }
                }
                if spellings.contains(where: { child in remoteSpellings.contains { overlaps(child, $0) } }) { return false }
            }
            return true
        }
        func ambiguous(_ parts: [String]) -> Bool {
            rows.contains { $0.parts.count == parts.count && $0.parts != parts &&
                zip($0.parts, parts).allSatisfy { same($0, $1) } }
        }
        func knownSpelling(_ path: [String]) -> [String]? {
            var result = path
            for _ in 0...32 {
                guard let prefix = aliases.keys.filter({ result.starts(with: $0) }).max(by: { $0.count < $1.count }),
                      let physical = aliases[prefix] else { return result }
                result = physical + result.dropFirst(prefix.count)
            }
            return nil
        }
        func addTwins(from old: [String], to new: [String]) {
            guard old != new else { return }
            aliases[old] = new
            for row in rows.filter({ $0.parts.starts(with: old) }) {
                if rows.count >= max(1024, listed.count * 4) { exceeded = true; return }
                rows.insert(Row(parts: new + row.parts.dropFirst(old.count), kind: row.kind))
            }
        }
        func lexical(_ parts: [String]) -> Bool? {
            guard !parts.contains("."), !parts.contains("..") else { return nil }
            var prefix = [String](), nonlocal = false
            for part in parts {
                prefix.append(part)
                if ambiguous(prefix) { return false }
                if let k = kind(prefix).0, k != .local { nonlocal = true }
            }
            if kind(parts).0 == .remote { return true }
            return nonlocal ? false : nil
        }

        // rowParent=true walks only local ancestors of a kernel row; it never
        // looks up the row's last component and never recurses into prepare().
        // The resulting prefix is also applied to its nested mount rows.
        func walk(_ original: [String], rowParent: Bool) -> Walk {
            var pending = original, hops = 0
            while hops <= 32 && !exceeded {
                if !rowParent {
                    let fast = lexical(pending)
                    if fast == false { return .membership(false) }
                    // An unseen more-specific mount may be represented under a synonym.
                    // A basename is only a reason to check/decline *before* touching it,
                    // never evidence that any file belongs to a remote filesystem.
                    let depth = fast == true ? kind(pending).1 : 0
                    let candidates = listed.filter { row in
                        guard let leaf = row.parts.last, !pending.starts(with: row.parts) else { return false }
                        return pending.dropFirst(max(0, depth)).contains { same($0, leaf) }
                    }.sorted { $0.parts.count < $1.parts.count }
                    for row in candidates {
                        if fast == true && unrelatedDataRootChild(row, within: pending) { continue }
                        guard prepared.insert(row).inserted else { continue }
                        if case .local(let parent) = walk(Array(row.parts.dropLast()), rowParent: true),
                           let leaf = row.parts.last { addTwins(from: row.parts, to: parent + [leaf]) }
                        else if row.kind != .remote { uncertainInner.insert(row) }
                    }
                    guard !exceeded, let physical = knownSpelling(pending) else { return .unknown }
                    if physical != pending { pending = physical; hops += 1; continue }
                    if let known = lexical(pending) {
                        // A plausible local/unknown nested mount with a parent inside
                        // a share cannot be checked by opening that parent. Decline.
                        if known && candidates.contains(where: { uncertainInner.contains($0) && !unrelatedDataRootChild($0, within: pending) }) { return .unknown }
                        return .membership(known)
                    }
                }
                var prefix = [String](), fd: Int32 = -1, restart = false
                defer { if fd >= 0 { close(fd) } }
                for (i, name) in pending.enumerated() {
                    if name == "." { continue }
                    if name == ".." {
                        if !prefix.isEmpty { prefix.removeLast() }
                        pending = prefix + pending.dropFirst(i + 1); restart = true; break
                    }
                    let parent = prefix; prefix.append(name)
                    guard !ambiguous(prefix) else { return .unknown }
                    switch kind(prefix).0 {
                    case .remote:
                        guard !rowParent else { return .unknown }
                        var rest = prefix
                        for child in pending.dropFirst(i + 1) {
                            if child == "." { continue }
                            guard child != ".." else { return .unknown }
                            rest.append(child)
                            guard !ambiguous(rest) else { return .unknown }
                        }
                        return .membership(kind(rest).0 == .remote)
                    case .local: break
                    default: return .unknown
                    }
                    guard kind(parent).0 == .local,
                          !riskyLeaves.contains(where: { same($0, name) }) else { return .unknown }
                    if fd < 0 { fd = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
                    guard fd >= 0 else { return .unknown }
                    willReadLocalLink?("/" + prefix.joined(separator: "/"))
                    var bytes = [UInt8](repeating: 0, count: Int(PATH_MAX))
                    let n = name.withCString { p in bytes.withUnsafeMutableBytes {
                        readlinkat(fd, p, $0.bindMemory(to: CChar.self).baseAddress!, $0.count)
                    } }
                    if n >= 0 {
                        guard n > 0, n < bytes.count, let target = String(bytes: bytes.prefix(n), encoding: .utf8) else { return .unknown }
                        let dest = (target.hasPrefix("/") ? [] : parent) + target.split(separator: "/").map(String.init)
                        guard dest != prefix else { return .unknown }
                        if !dest.contains("..") { addTwins(from: prefix, to: dest.filter { $0 != "." }) }
                        hops += 1; pending = dest + pending.dropFirst(i + 1); restart = true; break
                    }
                    guard errno == EINVAL else { return .unknown }
                    if i + 1 < pending.count {
                        let child = name.withCString { openat(fd, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
                        guard child >= 0 else { return .unknown }
                        close(fd); fd = child
                    }
                }
                if !restart { return .local(prefix) }
            }
            return .unknown
        }
        if case .membership(true) = walk(url.path.split(separator: "/").map(String.init), rowParent: false) { return true }
        return false
    }
}
