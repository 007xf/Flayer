import Darwin
import Foundation

/// Optional v1 journal extension for explicitly approved destination directories. A preparing
/// transaction has made no media moves. A removing transaction has finished all media and DB
/// work. Replaying either checkpoint therefore needs only a reverse walk of verified directories.
struct OrganizerDirectoryPlan: Codable, Sendable {
    typealias Failure = LocalFileOrganizer.Failure
    typealias FS = OrganizerFS
    enum Stage: String, Codable, Sendable { case preparing, installed, removing }
    struct Directory: Codable, Equatable, Sendable {
        let path: String
        /// nil means the immediate parent is an earlier entry in this plan.
        let existingParent: FS.Key?
        var created: FS.Key? = nil
        var retained: Bool? = nil
        // Reconstruct the journal-owned staging name, never a path supplied by a receipt.
        var retainedInStaging: Bool? = nil
    }

    // Older plans used a separate root-level temporary name per folder. New plans
    // put the normally-permissioned folders inside one private workspace instead.
    private struct Workspace: Codable, Sendable {
        var key: FS.Key?
        var retained: Bool?
    }
    private var workspace: Workspace? = nil
    var workspaceName: String { ".flayer-mkdir-\(nonce.uuidString)-stage" }
    var leftBehindDirectories: [String] {
        let folders = entries.indices.compactMap { i -> String? in
            guard entries[i].retained == true else { return nil }
            return entries[i].retainedInStaging == true ? temporaryName(i) : entries[i].path
        }
        return folders + (workspace?.retained == true ? [workspaceName] : [])
    }

    private let nonce: UUID
    private(set) var entries: [Directory]
    var stage: Stage = .preparing

    private static func parentPath(_ path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return String(path[..<slash])
    }

    func needsDirectory(_ target: String) -> Bool {
        let path = Self.parentPath(target)
        return entries.contains { $0.path == path }
    }

    /// Collect unique absent prefixes in parent-first order. Walk existing components with
    /// the same no-follow, exact-spelling and volume constraints as a normal move.
    static func preview(_ targets: [String], root: FS.FD, key: FS.Key) throws -> OrganizerDirectoryPlan? {
        var entries: [Directory] = [], known: [String: Directory] = [:]
        let destinations = Set(targets.map(FS.canonicalKey))
        for target in targets {
            let bits = try FS.named(target)
            var current = root, prefix = "", missing = false
            for bit in bits.dropLast() {
                prefix = prefix.isEmpty ? bit : prefix + "/" + bit
                let canonical = FS.canonicalKey(prefix)
                guard !destinations.contains(canonical) else { throw Failure.ambiguousPlan }
                if !missing {
                    let raw = openat(current.value, bit, FS.dirFlags)
                    if raw >= 0 {
                        current = try FS.FD(raw)
                        try FS.exactName(current, bit)
                        guard (try FS.info(current)).st_dev == key.device else { throw Failure.unsupportedFilesystem }
                        guard known[canonical] == nil else { throw Failure.changed }
                        continue
                    }
                    let code = errno
                    guard code == ENOENT else { throw FS.error(code) }
                    try FS.writable(current)
                }
                let anchor = missing ? nil : FS.Key(try FS.info(current))
                let entry = Directory(path: prefix, existingParent: anchor)
                if let earlier = known[canonical] {
                    guard earlier == entry else { throw Failure.ambiguousPlan }
                } else {
                    guard entries.count < FS.maxBatch else { throw Failure.ambiguousPlan }
                    known[canonical] = entry
                    entries.append(entry)
                }
                missing = true
            }
        }
        return entries.isEmpty ? nil : .init(workspace: Workspace(), nonce: UUID(), entries: entries)
    }

    /// Never treat an arbitrary relative path (or a Trash path) as a directory cleanup target.
    func validate(_ record: OrganizerRecord, occupied: Set<String>) throws {
        guard record.action == .move, !entries.isEmpty, entries.count <= FS.maxBatch else { throw Failure.journalInvalid }
        if stage == .preparing && record.phase != .applying && record.phase != .undone { throw Failure.journalInvalid }
        if stage == .removing && record.phase != .undoing && record.phase != .indexingUndo && record.phase != .undone {
            throw Failure.journalInvalid
        }
        if let workspace {
            guard stage == .preparing, workspace.key.map({ $0.device == record.root.device && $0 != record.root }) ?? true,
                  workspace.key != nil || entries.allSatisfy({ $0.created == nil }) else { throw Failure.journalInvalid }
        }
        var paths = Set<String>(), names = occupied, keys = Set([record.root]), pending = false
        if let key = workspace?.key { keys.insert(key) }
        for entry in entries {
            _ = try FS.named(entry.path)
            let parent = Self.parentPath(entry.path)
            guard names.insert(FS.canonicalKey(entry.path)).inserted,
                  (entry.existingParent == nil) == paths.contains(parent),
                  entry.existingParent.map({ $0.device == record.root.device }) ?? true,
                  !parent.isEmpty || entry.existingParent == record.root else { throw Failure.journalInvalid }
            paths.insert(entry.path)
            if let identity = entry.created {
                guard !pending, identity.device == record.root.device, keys.insert(identity).inserted else {
                    throw Failure.journalInvalid
                }
            } else {
                guard stage == .preparing else { throw Failure.journalInvalid }
                pending = true
            }
        }
        var used = Set<String>()
        for step in record.steps {
            var path = Self.parentPath(step.to)
            guard let parent = entries.first(where: { $0.path == path }) else {
                guard step.toParent != nil else { throw Failure.journalInvalid }
                continue
            }
            guard step.toParent == (stage == .preparing ? nil : parent.created) else { throw Failure.journalInvalid }
            while paths.contains(path) {
                used.insert(path)
                path = Self.parentPath(path)
            }
        }
        guard used == paths else { throw Failure.journalInvalid }
    }

    private func temporaryName(_ i: Int) -> String { ".flayer-mkdir-\(nonce.uuidString)-\(i)" }

    private func verifiedParent(_ entry: Directory, root: FS.FD, key: FS.Key) throws -> (FS.FD, String) {
        // Check every planned ancestor. A user may have moved the immediate parent
        // (with its original inode) back underneath a replacement grandparent.
        let bits = try FS.named(entry.path)
        var dir = root, path = "", identity = key
        for bit in bits.dropLast() {
            path = path.isEmpty ? bit : path + "/" + bit
            dir = try FS.FD(openat(dir.value, bit, FS.dirFlags))
            try FS.exactName(dir, bit)
            let next = FS.Key(try FS.info(dir))
            guard next.device == key.device else { throw Failure.unsupportedFilesystem }
            if let ancestor = entries.first(where: { $0.path == path }) {
                guard ancestor.created == next, ancestor.existingParent.map({ $0 == identity }) ?? true else {
                    throw Failure.changed
                }
            }
            identity = next
        }
        if let expected = entry.existingParent, identity != expected { throw Failure.changed }
        try FS.writable(dir)
        return (dir, bits[bits.count - 1])
    }

    /// execute() durably writes the workspace intent and nonce before this first mkdir.
    /// Only the private workspace is 0700. The kernel applies the process umask to
    /// each real folder; never read it by temporarily changing a process-wide setting.
    func install(_ record: inout OrganizerRecord, root: FS.FD, journal: OrganizerJournal, dir: FS.FD) throws {
        var plan = self
        guard workspace != nil else { throw Failure.journalInvalid }
        guard mkdirat(root.value, workspaceName, 0o700) == 0 else {
            // A collision is not evidence that an existing directory belongs to us.
            let failure = FS.error(errno)
            plan.workspace = nil
            record.directoryPlan = plan
            try journal.write(record, dir: dir)
            throw failure
        }
        let staging = try FS.privateDirectory(root, workspaceName, create: false)
        try FS.exactName(staging, workspaceName)
        let workspaceKey = FS.Key(try FS.info(staging))
        try FS.sync(root)
        plan.workspace?.key = workspaceKey
        record.directoryPlan = plan
        try journal.write(record, dir: dir)
        for i in entries.indices {
            let entry = entries[i], name = temporaryName(i)
            let (parent, leaf) = try plan.verifiedParent(entry, root: root, key: record.root)
            guard mkdirat(staging.value, name, 0o777) == 0 else { throw FS.error(errno) }
            let staged = try FS.FD(openat(staging.value, name, FS.dirFlags))
            try FS.exactName(staged, name)
            let info = try FS.info(staged)
            guard info.st_uid == geteuid(), info.st_dev == record.root.device else { throw Failure.changed }
            let created = FS.Key(info)
            try FS.sync(staging)
            plan.entries[i].created = created
            record.directoryPlan = plan
            try journal.write(record, dir: dir)
            try Self.verifyName(root, workspaceName, key: workspaceKey)
            try Self.verifyName(staging, name, key: created)
            guard renameatx_np(root.value, workspaceName + "/" + name, root.value, entry.path, FS.exclusive) == 0 else {
                throw FS.error(errno)
            }
            let installed = try FS.FD(openat(parent.value, leaf, FS.dirFlags))
            try FS.exactName(installed, leaf)
            guard FS.Key(try FS.info(installed)) == created else { throw Failure.changed }
            try FS.sync(parent)
            try FS.sync(staging)
        }
        guard try Self.removeEmpty(staging, from: root, name: workspaceName) else { throw Failure.changed }
        plan.workspace = nil
        for i in record.steps.indices where record.steps[i].toParent == nil {
            let path = Self.parentPath(record.steps[i].to)
            guard let key = plan.entries.first(where: { $0.path == path })?.created else { throw Failure.journalInvalid }
            record.steps[i].toParent = key
        }
        plan.stage = .installed
        record.directoryPlan = plan
        try journal.write(record, dir: dir)
    }

    /// Never recurse, and never remove by an unverified public name. If a directory is
    /// populated, even by a hidden file, leave it exactly where it is. The kernel's final
    /// AT_REMOVEDIR check handles an arrival between enumeration and removal.
    private static func empty(_ dir: FS.FD) throws -> Bool {
        let fd = dup(dir.value)
        guard fd >= 0 else { throw FS.error(errno) }
        guard let stream = fdopendir(fd) else { let code = errno; _ = close(fd); throw FS.error(code) }
        defer { closedir(stream) }
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw FS.error(errno) }
                return true
            }
            let name = withUnsafeBytes(of: &entry.pointee.d_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            if name != "." && name != ".." { return false }
        }
    }

    private static func verifyName(_ parent: FS.FD, _ name: String, key: FS.Key) throws {
        var s = stat()
        guard fstatat(parent.value, name, &s, AT_SYMLINK_NOFOLLOW) == 0 else { throw FS.error(errno) }
        guard s.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR), FS.Key(s) == key else { throw Failure.changed }
    }

    /// The caller has verified either the journaled inode or an exact, private
    /// write-ahead staging name. Never traverse or unlink a file in a directory.
    private static func removeEmpty(_ child: FS.FD, from parent: FS.FD, name: String) throws -> Bool {
        try FS.exactName(child, name)
        guard try empty(child) else { return false }
        try verifyName(parent, name, key: FS.Key(try FS.info(child)))
        if unlinkat(parent.value, name, AT_REMOVEDIR) != 0 {
            let code = errno
            if code == ENOTEMPTY || code == EEXIST { return false }
            throw FS.error(code)
        }
        try FS.sync(parent)
        return true
    }

    private func cleanWorkspace(_ workspace: Workspace, root: FS.FD, key: FS.Key) throws -> Bool {
        let dir = try FS.privateDirectory(root, workspaceName, create: false)
        try FS.exactName(dir, workspaceName)
        if let expected = workspace.key {
            guard FS.Key(try FS.info(dir)) == expected else { throw Failure.changed }
            // At most one child can be in flight: immediately before the inode
            // checkpoint (first pending), or immediately after it (last recorded).
            let next = entries.firstIndex { $0.created == nil } ?? entries.count
            for i in [next - 1, next] where entries.indices.contains(i) {
                let name = temporaryName(i)
                let fd = openat(dir.value, name, FS.dirFlags)
                if fd < 0 && errno == ENOENT { continue }
                let child = try FS.FD(fd)
                let stat = try FS.info(child)
                guard stat.st_uid == geteuid(), stat.st_dev == key.device,
                      entries[i].created.map({ $0 == FS.Key(stat) }) ?? true else { throw Failure.changed }
                try Self.verifyName(root, workspaceName, key: expected)
                guard try Self.removeEmpty(child, from: dir, name: name) else { return false }
            }
        }
        // No inode recorded yet: only the exact empty, owner-private workspace
        // itself may be removed. Never inspect unknown contents for cleanup.
        return try Self.removeEmpty(dir, from: root, name: workspaceName)
    }

    private static func cannotIdentify(_ error: Failure) -> Bool {
        switch error {
        case .changed, .ambiguousPlan, .unsafePath, .unsupportedFilesystem, .notWritable,
             .untrustedStorage, .destinationExists: return true
        default: return false
        }
    }

    /// A case-only rename can return ENOENT on a case-sensitive volume. For
    /// reporting only, check for the journaled inode under a different spelling.
    /// No alias discovered here is ever used by a removal or a rename.
    private static func recasedChild(in parent: FS.FD, named bit: String, expected: FS.Key) throws -> FS.FD? {
        guard fpathconf(parent.value, _PC_CASE_SENSITIVE) != 0 else { return nil }
        let fd = openat(parent.value, ".", FS.dirFlags)
        guard fd >= 0 else { throw FS.error(errno) }
        guard let stream = fdopendir(fd) else { let code = errno; _ = close(fd); throw FS.error(code) }
        defer { closedir(stream) }
        while true {
            errno = 0
            guard let raw = readdir(stream) else {
                guard errno == 0 else { throw FS.error(errno) }
                return nil
            }
            guard raw.pointee.d_ino == expected.inode else { continue }
            let size = Int(raw.pointee.d_namlen)
            let name = withUnsafeBytes(of: &raw.pointee.d_name) { String(decoding: $0.prefix(size), as: UTF8.self) }
            guard FS.canonicalKey(name) == FS.canonicalKey(bit) else { continue }
            let child = try FS.FD(openat(parent.value, name, FS.dirFlags))
            return try FS.Key(FS.info(child)) == expected ? child : nil
        }
    }

    private enum RemainingLocation: Equatable { case planned, staging }

    /// A replacement ancestor can prevent cleanup even when a particular child
    /// is already gone. Probe only the planned names and our own staging slot.
    private func remainingLocation(_ entry: Directory, name: String, root: FS.FD, key: FS.Key) throws -> RemainingLocation? {
        var staged = stat()
        if fstatat(root.value, name, &staged, AT_SYMLINK_NOFOLLOW) == 0 { return .staging }
        guard errno == ENOENT else { throw FS.error(errno) }
        var dir = root, path = ""
        for bit in try FS.named(entry.path) {
            path = path.isEmpty ? bit : path + "/" + bit
            let fd = openat(dir.value, bit, FS.dirFlags)
            if fd < 0 && errno == ENOENT {
                guard let expected = entries.first(where: { $0.path == path })?.created,
                      let alias = try Self.recasedChild(in: dir, named: bit, expected: expected) else { return nil }
                dir = alias
            } else {
                dir = try FS.FD(fd)
            }
            guard (try FS.info(dir)).st_dev == key.device else { throw Failure.unsupportedFilesystem }
        }
        return .planned
    }

    mutating func clean(root: FS.FD, key: FS.Key) throws {
        if let workspace {
            do {
                if try !cleanWorkspace(workspace, root: root, key: key) { self.workspace?.retained = true }
            } catch Failure.notFound { /* Not created, or already removed. */ }
            catch let failure as Failure where Self.cannotIdentify(failure) { self.workspace?.retained = true }
        }
        for i in entries.indices.reversed() {
            let entry = entries[i], name = temporaryName(i)
            do {
                if let created = entry.created {
                    if try !removeCreated(entry, created: created, name: name, root: root, key: key) {
                        entries[i].retained = true
                    }
                } else if workspace == nil, stage == .preparing, i == entries.firstIndex(where: { $0.created == nil }) {
                    // A pre-workspace v1 record also durably encoded its nonce.
                    // Only the first pending private name could have been created.
                    let staged = try FS.privateDirectory(root, name, create: false)
                    if try !Self.removeEmpty(staged, from: root, name: name) {
                        entries[i].retained = true
                        entries[i].retainedInStaging = true
                    }
                }
            } catch let failure as Failure where (stage == .removing || stage == .preparing)
                && (failure == .notFound || Self.cannotIdentify(failure)) {
                // These checkpoints have no media or index work outstanding.
                // Preserve unidentifiable folders, but not phantom leftovers on replay.
                let location: RemainingLocation?
                if entry.created == nil {
                    location = failure == .notFound ? nil : .staging
                } else {
                    do { location = try remainingLocation(entry, name: name, root: root, key: key) }
                    catch Failure.notFound { location = nil }
                    catch let error as Failure where Self.cannotIdentify(error) { location = .planned }
                }
                entries[i].retained = location != nil
                entries[i].retainedInStaging = location == .staging ? true : nil
            }
        }
    }

    private func removeCreated(_ entry: Directory, created: FS.Key, name: String, root: FS.FD, key: FS.Key) throws -> Bool {
        var staged = stat()
        if fstatat(root.value, name, &staged, AT_SYMLINK_NOFOLLOW) != 0 {
            guard errno == ENOENT else { throw FS.error(errno) }
            let (parent, leaf) = try verifiedParent(entry, root: root, key: key)
            let candidate = try FS.FD(openat(parent.value, leaf, FS.dirFlags))
            try FS.exactName(candidate, leaf)
            guard FS.Key(try FS.info(candidate)) == created, try Self.empty(candidate) else { return false }
            guard renameatx_np(root.value, entry.path, root.value, name, FS.exclusive) == 0 else {
                throw FS.error(errno)
            }
            try FS.sync(parent)
            try FS.sync(root)
            guard fstatat(root.value, name, &staged, AT_SYMLINK_NOFOLLOW) == 0 else { throw FS.error(errno) }
            if FS.Key(staged) != created {
                // A replacement won the race before our exclusive rename. Return it
                // only to the very same verified parent, never overwriting a new entry.
                let (parent, _) = try verifiedParent(entry, root: root, key: key)
                guard renameatx_np(root.value, name, root.value, entry.path, FS.exclusive) == 0 else { throw FS.error(errno) }
                try FS.sync(parent)
                try FS.sync(root)
                throw Failure.changed
            }
        }
        guard FS.Key(staged) == created else { throw Failure.changed }
        let child = try FS.FD(openat(root.value, name, FS.dirFlags))
        guard FS.Key(try FS.info(child)) == created else { throw Failure.changed }
        if try Self.removeEmpty(child, from: root, name: name) { return true }
        // A concurrent write won. Restore the populated directory only if still safe.
        let (parent, _) = try verifiedParent(entry, root: root, key: key)
        try Self.verifyName(root, name, key: created)
        guard renameatx_np(root.value, name, root.value, entry.path, FS.exclusive) == 0 else { throw FS.error(errno) }
        try FS.sync(parent)
        try FS.sync(root)
        return false
    }
}
