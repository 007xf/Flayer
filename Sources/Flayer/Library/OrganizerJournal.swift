import Darwin
import Foundation

struct OrganizerStep: Codable, Sendable {
    let from: String
    let to: String
    let file: OrganizerFS.FileStamp
    let fromParent: OrganizerFS.Key
    var toParent: OrganizerFS.Key?
}

struct OrganizerRecord: Codable, Sendable {
    let version: Int
    let id: UUID
    let root: OrganizerFS.Key
    let action: LocalFileOrganizer.Action
    let created: Date
    var phase: LocalFileOrganizer.Phase
    var steps: [OrganizerStep]
    var directoryPlan: OrganizerDirectoryPlan? = nil

    var receipt: LocalFileOrganizer.Receipt {
        .init(id: id, action: action, phase: phase, created: created, entries: steps.map {
            .init(from: $0.from, to: action == .move ? $0.to : nil)
        }, leftBehindDirectories: directoryPlan?.leftBehindDirectories ?? [])
    }
}

/// Write-ahead records are outside the media root. The scope, private directory and
/// file descriptors are checked again for every operation. No media contents are ever journaled.
struct OrganizerJournal {
    let parent: URL
    var syncNewDirectory: @Sendable (OrganizerFS.FD) throws -> Void = { try OrganizerFS.sync($0) }
    static let name = "FlayerOrganizer-v1"
    static let limit = 2 * 1024 * 1024

    /// flock is shared by independently-created organizer actors (or another app instance).
    /// No actor suspension occurs inside the locked body.
    func withLock<T>(create: Bool, _ body: (OrganizerFS.FD) throws -> T) throws -> T {
        let top = try OrganizerFS.directory(OrganizerFS.validateURL(parent))
        let dir = try OrganizerFS.privateDirectory(top, Self.name, create: create)
        if create { try OrganizerFS.sync(top) }
        guard flock(dir.value, LOCK_EX) == 0 else { throw OrganizerFS.error(errno) }
        defer { _ = flock(dir.value, LOCK_UN) }
        return try body(dir)
    }

    private func prefix(_ key: OrganizerFS.Key) -> String {
        "\(key.device)-\(key.inode)-\(key.birthSec)-\(key.birthNano)-"
    }
    private func name(_ id: UUID, _ key: OrganizerFS.Key) -> String { prefix(key) + id.uuidString + ".json" }
    private func liveName(_ key: OrganizerFS.Key) -> String { "active-" + prefix(key) + "v1.json" }

    // Exactly one durable in-flight slot per folder. Normal writes never scan the undo history.
    private func active(_ key: OrganizerFS.Key, dir: OrganizerFS.FD) throws -> OrganizerRecord? {
        do { return try decodeFile(liveName(key), id: nil, key: key, dir: dir) }
        catch LocalFileOrganizer.Failure.notFound { return nil }
    }

    private func archive(_ rec: OrganizerRecord, dir: OrganizerFS.FD) throws {
        let flags = UInt32(RENAME_NOFOLLOW_ANY) | (rec.phase == .applied ? UInt32(RENAME_EXCL) : 0)
        guard renameatx_np(dir.value, liveName(rec.root), dir.value, name(rec.id, rec.root), flags) == 0 else {
            throw OrganizerFS.error(errno)
        }
        try OrganizerFS.sync(dir)
    }

    func outstanding(_ key: OrganizerFS.Key, dir: OrganizerFS.FD) throws -> UUID? {
        guard let rec = try active(key, dir: dir) else { return nil }
        if rec.phase != .applied && rec.phase != .undone { return rec.id }
        // Crash after persisting the final phase but before archiving it: metadata-only repair.
        try archive(rec, dir: dir)
        return nil
    }


    func receipts(_ key: OrganizerFS.Key, in dir: OrganizerFS.FD) throws -> [LocalFileOrganizer.Receipt] {
        var result: [LocalFileOrganizer.Receipt] = []
        try forEachRecord(key, in: dir) { result.append($0.receipt) }
        return result
    }

    func forEachRecord(_ key: OrganizerFS.Key, in dir: OrganizerFS.FD, _ body: (OrganizerRecord) throws -> Void) throws {
        let fd = dup(dir.value)
        guard fd >= 0 else { throw OrganizerFS.error(errno) }
        guard let stream = fdopendir(fd) else { let e = errno; _ = close(fd); throw OrganizerFS.error(e) }
        defer { closedir(stream) }
        let p = prefix(key); var ids: [UUID] = []
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw OrganizerFS.error(errno) }; break
            }
            let text = withUnsafeBytes(of: &entry.pointee.d_name) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
            if text.hasPrefix(p), text.hasSuffix(".json"),
               let id = UUID(uuidString: String(text.dropFirst(p.count).dropLast(5))) { ids.append(id) }
        }
        let current = try active(key, dir: dir)
        for id in ids where id != current?.id {
            try body(decodeFile(name(id, key), id: id, key: key, dir: dir))
        }
        if let current { try body(current) }
    }

    func read(_ id: UUID, key: OrganizerFS.Key, dir: OrganizerFS.FD) throws -> OrganizerRecord {
        if let current = try active(key, dir: dir), current.id == id { return current }
        return try decodeFile(name(id, key), id: id, key: key, dir: dir)
    }

    private func decodeFile(_ path: String, id: UUID?, key: OrganizerFS.Key, dir: OrganizerFS.FD) throws -> OrganizerRecord {
        let f = try OrganizerFS.FD(openat(dir.value, path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK))
        let s = try OrganizerFS.info(f)
        guard s.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), s.st_nlink == 1, s.st_uid == geteuid(),
              s.st_mode & 0o077 == 0, s.st_size > 0, s.st_size <= Self.limit else { throw LocalFileOrganizer.Failure.journalInvalid }
        var data = Data(count: Int(s.st_size))
        try data.withUnsafeMutableBytes { buf in
            var pos = 0
            while pos < buf.count {
                let r = Darwin.read(f.value, buf.baseAddress!.advanced(by: pos), buf.count - pos)
                if r < 0 && errno == EINTR { continue }
                guard r > 0 else { throw LocalFileOrganizer.Failure.journalInvalid }; pos += r
            }
        }
        guard let rec = try? JSONDecoder().decode(OrganizerRecord.self, from: data),
              rec.version == 1, (id == nil || rec.id == id), rec.root == key, !rec.steps.isEmpty,
              rec.steps.count <= OrganizerFS.maxBatch else {
            throw LocalFileOrganizer.Failure.journalInvalid
        }
        var occupied = Set<String>()
        for (i, step) in rec.steps.enumerated() {
            _ = try OrganizerFS.named(step.from); _ = try OrganizerFS.named(step.to, allowTrash: rec.action == .trash)
            if rec.action == .trash && step.to != LocalFileOrganizer.trashPath(rec.id, index: i) { throw LocalFileOrganizer.Failure.journalInvalid }
            guard occupied.insert(OrganizerFS.canonicalKey(step.from)).inserted,
                  occupied.insert(OrganizerFS.canonicalKey(step.to)).inserted else { throw LocalFileOrganizer.Failure.journalInvalid }
        }
        if let plan = rec.directoryPlan {
            try plan.validate(rec, occupied: occupied)
        } else if rec.steps.contains(where: { $0.toParent == nil }) {
            throw LocalFileOrganizer.Failure.journalInvalid
        }
        return rec
    }

    func write(_ rec: OrganizerRecord, dir: OrganizerFS.FD, new: Bool = false, didPublish: () -> Void = {}) throws {
        let live = try active(rec.root, dir: dir)
        if let live, live.id != rec.id {
            if live.phase == .applied || live.phase == .undone { try archive(live, dir: dir) }
            else { throw LocalFileOrganizer.Failure.recoveryRequired(live.id) }
        }
        if new {
            var existing = stat()
            guard fstatat(dir.value, name(rec.id, rec.root), &existing, AT_SYMLINK_NOFOLLOW) != 0 else {
                throw LocalFileOrganizer.Failure.journalInvalid
            }
            guard errno == ENOENT else { throw OrganizerFS.error(errno) }
        }
        let requireEmpty = new || live?.id != rec.id
        let data = try JSONEncoder().encode(rec)
        guard data.count <= Self.limit else { throw LocalFileOrganizer.Failure.journalInvalid }
        let tmp = ".write-" + UUID().uuidString, final = liveName(rec.root)
        let f = try OrganizerFS.FD(openat(dir.value, tmp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600))
        // Only the unique temporary journal file we have just created, never user media.
        defer { _ = unlinkat(dir.value, tmp, 0) }
        try data.withUnsafeBytes { buf in
            var pos = 0
            while pos < buf.count {
                let r = Darwin.write(f.value, buf.baseAddress!.advanced(by: pos), buf.count - pos)
                if r < 0 && errno == EINTR { continue }
                guard r > 0 else { throw OrganizerFS.error(r == 0 ? EIO : errno) }; pos += r
            }
        }
        try OrganizerFS.sync(f)
        let flags = UInt32(RENAME_NOFOLLOW_ANY) | (requireEmpty ? UInt32(RENAME_EXCL) : 0)
        guard renameatx_np(dir.value, tmp, dir.value, final, flags) == 0 else { throw OrganizerFS.error(errno) }
        didPublish() // The live name is visible even if the next directory sync fails.
        if new { try syncNewDirectory(dir) } else { try OrganizerFS.sync(dir) }
        if rec.phase == .applied || rec.phase == .undone { try archive(rec, dir: dir) }
    }
}
