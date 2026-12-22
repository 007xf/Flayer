import Foundation
import os

/// Non-UI, folder-scoped organizer. A preview has no filesystem side effects and is not
/// permission to write. The presentation layer must show the exact entries and call the
/// matching confirmation method only after an affirmative user gesture.
public actor LocalFileOrganizer {
    public enum Action: String, Codable, Sendable { case move, trash }
    public enum Phase: String, Codable, Sendable { case applying, indexingApply, applied, undoing, indexingUndo, undone }
    public enum Failure: Error, Equatable, Sendable {
        case unauthorized, unsafeRoot, unsafePath, notFound, notWritable, unsupportedFilesystem
        case notRegularFile, destinationExists, ambiguousPlan, changed, untrustedStorage
        case invalidConfirmation, expired, tooManyPlans, wrongState, journalInvalid
        case recoveryRequired(UUID), indexPending(UUID), indexConflict, io(Int32)
    }
    public struct Move: Equatable, Sendable {
        public let from, to: String
        public init(from: String, to: String) { self.from = from; self.to = to }
    }
    public struct Entry: Equatable, Sendable {
        public let from: String
        /// nil means recoverable, app-managed Trash inside this library, not permanent deletion.
        public let to: String?
    }
    public struct Preview: Sendable {
        public let id: UUID
        public let action: Action
        public let entries: [Entry]
        /// Relative paths, in creation order. Display alongside the moves before confirmation.
        public private(set) var missingParents: [String] = []

        init(id: UUID, action: Action, entries: [Entry]) {
            self.id = id; self.action = action; self.entries = entries
        }

        fileprivate func withParents(_ paths: [String]) -> Self {
            var preview = self
            preview.missingParents = paths
            return preview
        }
    }
    public struct QuarantineItem: Equatable, Sendable {
        public let transactionID: UUID
        public let originalPath: String
        public let created: Date
        public let phase: Phase
    }
    public struct Confirmation: Sendable {
        public let previewID: UUID
        fileprivate let nonce: UUID
    }
    /// The changed file names are precisely the selected record's entries. On .undone,
    /// the direction is reversed. Nonfinal receipts require recovery, not re-indexing as success.
    public struct Receipt: Sendable {
        public let id: UUID
        public let action: Action
        public let phase: Phase
        public let created: Date
        public let entries: [Entry]
        /// Planned relative paths retained or not verifiably removed during cleanup.
        /// A moved or re-cased directory may no longer exist at its planned spelling.
        public internal(set) var leftBehindDirectories: [String] = []
    }

    private struct Pending {
        let record: OrganizerRecord
        let expires: TimeInterval
        var token: UUID?
    }
    private let rootURL: URL, rootKey: OrganizerFS.Key, store: OrganizerJournal
    /// Only a confirmed run may convert a Cinema preview into a durable library binding.
    struct Registration: Sendable {
        let authorized: @MainActor @Sendable () -> Bool
        let index: @Sendable (OrganizerRecord, OrganizerIndexPass) throws -> Void
        var rollback: (@MainActor @Sendable () throws -> Void)? = nil
    }
    typealias Register = @MainActor @Sendable () throws -> Registration
    private var registerOnRun: Register?
    private var provisionalAfterFailedRollback: Registration?
    private var authorized: @MainActor @Sendable () -> Bool
    private let eligible: @Sendable (String) -> Bool
    private let scope: (@Sendable ([String]) throws -> Void)?
    private let clock: @Sendable () -> TimeInterval
    private let afterMove: (@Sendable (Int) throws -> Void)?
    private var index: (@Sendable (OrganizerRecord, OrganizerIndexPass) throws -> Void)?
    private let didFinish: (@MainActor @Sendable (Receipt) async -> Void)?
    public nonisolated static func isTrashedLibraryURL(_ url: URL) -> Bool { url.scheme == "flayer-organizer-trash" }
    private var pending: [UUID: Pending] = [:]
    /// Approved previews are memory-only, one-use and expire after five minutes (monotonic).
    static let ttl: TimeInterval = 300

    init(root: URL, stateParent: URL, authorized: @escaping @MainActor @Sendable () -> Bool = { true },
         eligible: @escaping @Sendable (String) -> Bool = { _ in true },
         scope: (@Sendable ([String]) throws -> Void)? = nil,
         registerOnRun: Register? = nil,
         syncNewJournalDirectory: @escaping @Sendable (OrganizerFS.FD) throws -> Void = { try OrganizerFS.sync($0) },
         clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         afterMove: (@Sendable (Int) throws -> Void)? = nil,
         index: (@Sendable (OrganizerRecord, OrganizerIndexPass) throws -> Void)? = nil,
         didFinish: (@MainActor @Sendable (Receipt) async -> Void)? = nil) throws {
        let path = try OrganizerFS.validateURL(root)
        let statePath = try OrganizerFS.validateURL(stateParent.appendingPathComponent(OrganizerJournal.name))
        let a = OrganizerFS.canonicalKey(path), b = OrganizerFS.canonicalKey(statePath)
        guard a != b, !a.hasPrefix(b + "/"), !b.hasPrefix(a + "/") else { throw Failure.unsafeRoot }
        self.rootURL = root; self.rootKey = try OrganizerFS.localRoot(root).1
        self.store = .init(parent: stateParent, syncNewDirectory: syncNewJournalDirectory); self.authorized = authorized
        self.scope = scope
        self.registerOnRun = registerOnRun
        self.eligible = eligible; self.clock = clock; self.afterMove = afterMove; self.index = index; self.didFinish = didFinish
    }

    static func trashPath(_ id: UUID, index: Int) -> String {
        "\(OrganizerFS.trash)/\(id.uuidString)-\(index)"
    }
    private func root() throws -> OrganizerFS.FD {
        let (f, key) = try OrganizerFS.localRoot(rootURL)
        guard key == rootKey else { throw Failure.changed }; return f
    }

    public func previewMoves(_ moves: [Move]) async throws -> Preview {
        try await previewMoves(moves, createMissingParents: false)
    }
    private func requirePreviewAccess() async throws {
        // An unregistered root permits a scoped, non-writing preview only. Undo and
        // recovery still require a real registration and cannot create one.
        if registerOnRun != nil { return }
        guard await authorized() else { throw Failure.unauthorized }
    }
    public func previewMoves(_ moves: [Move], createMissingParents: Bool) async throws -> Preview {
        try await requirePreviewAccess()
        return try preview(action: .move, entries: moves.map { .init(from: $0.from, to: $0.to) },
                           createMissingParents: createMissingParents)
    }
    public func previewTrash(_ relativeFiles: [String]) async throws -> Preview {
        try await requirePreviewAccess()
        return try preview(action: .trash, entries: relativeFiles.map { .init(from: $0, to: nil) })
    }
    private func checkScope(_ entries: [Entry]) throws {
        try scope?(entries.flatMap { [$0.from] + ($0.to.map { [$0] } ?? []) })
    }

    private func preview(action: Action, entries: [Entry], createMissingParents: Bool = false) throws -> Preview {
        guard !entries.isEmpty, entries.count <= OrganizerFS.maxBatch else { throw Failure.ambiguousPlan }
        try checkScope(entries)
        let f = try root(), now = clock(), id = UUID()
        pending = pending.filter { $0.value.expires > now }
        guard pending.count < 64 else { throw Failure.tooManyPlans }
        var occupied = Set<String>(), stamps = Set<OrganizerFS.Key>(), steps: [OrganizerStep] = []
        guard entries.allSatisfy({ eligible($0.from) && $0.to.map(eligible) != false }) else { throw Failure.unauthorized }
        let plan = createMissingParents
            ? try OrganizerDirectoryPlan.preview(entries.compactMap(\.to), root: f, key: rootKey) : nil
        var existingTrash: OrganizerFS.FD?
        if action == .trash {
            do { existingTrash = try OrganizerFS.privateDirectory(f, OrganizerFS.trash, create: false) }
            catch Failure.notFound { /* An absent quarantine is created only after explicit confirmation. */ }
        }
        for (i, entry) in entries.enumerated() {
            let src = entry.from, dst = entry.to ?? Self.trashPath(id, index: i)
            let (ad, leaf) = try OrganizerFS.parent(src, root: f, key: rootKey)
            guard let file = try OrganizerFS.stamp(ad, leaf, device: rootKey.device) else { throw Failure.notFound }
            guard stamps.insert(file.key).inserted, occupied.insert(OrganizerFS.canonicalKey(src)).inserted,
                  occupied.insert(OrganizerFS.canonicalKey(dst)).inserted else { throw Failure.ambiguousPlan }
            var targetParent: OrganizerFS.Key?
            if action == .move && plan?.needsDirectory(dst) != true {
                let (bd, bl) = try OrganizerFS.parent(dst, root: f, key: rootKey)
                guard try OrganizerFS.stamp(bd, bl, device: rootKey.device) == nil else { throw Failure.destinationExists }
                targetParent = OrganizerFS.Key(try OrganizerFS.info(bd))
            }
            if let existingTrash {
                let leaf = String(dst.split(separator: "/").last!)
                guard try OrganizerFS.stamp(existingTrash, leaf, device: rootKey.device) == nil else { throw Failure.destinationExists }
                targetParent = OrganizerFS.Key(try OrganizerFS.info(existingTrash))
            }
            steps.append(.init(from: src, to: dst, file: file, fromParent: OrganizerFS.Key(try OrganizerFS.info(ad)), toParent: targetParent))
        }
        let record = OrganizerRecord(version: 1, id: id, root: rootKey, action: action, created: Date(),
                                     phase: .applying, steps: steps, directoryPlan: plan)
        try plan?.validate(record, occupied: occupied)
        pending[id] = Pending(record: record, expires: now + Self.ttl)
        return Preview(id: id, action: action, entries: entries).withParents(plan?.entries.map(\.path) ?? [])
    }

    public func confirmMoves(_ previewID: UUID) throws -> Confirmation { try confirm(previewID, for: .move) }
    public func confirmTrash(_ previewID: UUID) throws -> Confirmation { try confirm(previewID, for: .trash) }
    public func cancel(_ previewID: UUID) { pending.removeValue(forKey: previewID) }

    private func confirm(_ id: UUID, for action: Action) throws -> Confirmation {
        guard var plan = pending[id], plan.record.action == action, plan.token == nil else { throw Failure.invalidConfirmation }
        guard clock() < plan.expires else { pending[id] = nil; throw Failure.expired }
        let nonce = UUID(); plan.token = nonce; pending[id] = plan
        return .init(previewID: id, nonce: nonce)
    }

    private enum Position { case original, moved }
    private func position(_ s: OrganizerStep, root f: OrganizerFS.FD) throws -> Position {
        let (ad, a) = try OrganizerFS.parent(s.from, root: f, key: rootKey)
        let (bd, b) = try OrganizerFS.parent(s.to, root: f, key: rootKey, trashOK: true)
        guard OrganizerFS.Key(try OrganizerFS.info(ad)) == s.fromParent,
              OrganizerFS.Key(try OrganizerFS.info(bd)) == s.toParent else { throw Failure.changed }
        let src = try OrganizerFS.stamp(ad, a, device: rootKey.device), dst = try OrganizerFS.stamp(bd, b, device: rootKey.device)
        if src == s.file && dst == nil { return .original }
        if src == nil && dst == s.file { return .moved }
        if (src == s.file && dst != nil) || (dst == s.file && src != nil) { throw Failure.destinationExists }
        throw Failure.changed
    }

    public func execute(_ ticket: Confirmation) async throws -> Receipt {
        guard let p = pending[ticket.previewID], p.token == ticket.nonce else { throw Failure.invalidConfirmation }
        pending[ticket.previewID] = nil // consume even if checking now fails; never replay after a partial failure
        guard clock() < p.expires else { throw Failure.expired }
        let binding: Registration?
        if let registerOnRun {
            _ = try root()
            try checkScope(p.record.receipt.entries)
            if let provisional = provisionalAfterFailedRollback {
                provisionalAfterFailedRollback = nil
                if await provisional.authorized() { binding = provisional }
                else { binding = try await registerOnRun() }
            } else { binding = try await registerOnRun() }
        } else { binding = nil }
        let access = binding?.authorized ?? authorized, preflightIndex = binding?.index ?? index
        let result: Receipt
        var journaled = false
        do {
            guard await access() else { throw Failure.unauthorized }
            guard clock() < p.expires else { throw Failure.expired }
            var record = p.record
            // Registration may change after preview/confirmation. Reject before creating even the journal/Trash.
            try checkScope(record.receipt.entries)
            result = try store.withLock(create: true) { dir in
                guard clock() < p.expires else { throw Failure.expired }
                let f = try root()
                if let id = try store.outstanding(rootKey, dir: dir) { throw Failure.recoveryRequired(id) }
                if record.action == .trash {
                    let quarantine = try OrganizerFS.privateDirectory(f, OrganizerFS.trash, create: true)
                    try OrganizerFS.sync(f)
                    let key = OrganizerFS.Key(try OrganizerFS.info(quarantine))
                    for i in record.steps.indices {
                        if let old = record.steps[i].toParent, old != key { throw Failure.changed }
                        record.steps[i].toParent = key
                    }
                }
                if let plan = record.directoryPlan {
                    let checked = try OrganizerDirectoryPlan.preview(record.steps.map(\.to), root: f, key: rootKey)
                    guard checked?.entries == plan.entries else { throw Failure.changed }
                }
                for step in record.steps {
                    if step.toParent == nil {
                        let (parent, leaf) = try OrganizerFS.parent(step.from, root: f, key: rootKey)
                        guard OrganizerFS.Key(try OrganizerFS.info(parent)) == step.fromParent,
                              try OrganizerFS.stamp(parent, leaf, device: rootKey.device) == step.file else { throw Failure.changed }
                    } else {
                        guard try position(step, root: f) == .original else { throw Failure.changed }
                    }
                }
                try preflightIndex?(record, .preflight)
                try store.write(record, dir: dir, new: true) {
                    // Recovery needs the binding from the moment the journal has its live name.
                    journaled = true
                    if let binding {
                        authorized = binding.authorized
                        index = binding.index
                        registerOnRun = nil
                    }
                }
                do {
                    if let plan = record.directoryPlan {
                        try plan.install(&record, root: f, journal: store, dir: dir)
                        for step in record.steps { guard try position(step, root: f) == .original else { throw Failure.changed } }
                    }
                    for (i, step) in record.steps.enumerated() {
                        try OrganizerFS.move(step, backwards: false, root: f, key: rootKey)
                        try afterMove?(i + 1)
                    }
                } catch { throw Failure.recoveryRequired(record.id) }
                return try finish(&record, applying: true, dir: dir)
            }
        } catch let primary {
            if !journaled, let binding, let rollback = binding.rollback {
                do { try await rollback() }
                catch {
                    provisionalAfterFailedRollback = binding
                    Log.library.error("Organizer provisional registration rollback failed: \(MediaLibrary.safeErrorSummary(error), privacy: .public)")
                }
            }
            throw primary
        }
        await didFinish?(result); return result
    }

    /// Whole-file renames have finished. This separate checkpoint is necessary: SQLite and
    /// the filesystem cannot commit atomically. Replaying this checkpoint changes no media.
    private func finish(_ record: inout OrganizerRecord, applying: Bool, dir: OrganizerFS.FD) throws -> Receipt {
        if let index {
            record.phase = applying ? .indexingApply : .indexingUndo
            do { try store.write(record, dir: dir) }
            catch { throw Failure.recoveryRequired(record.id) }
            do { try index(record, applying ? .apply : .undo) }
            catch { throw Failure.indexPending(record.id) }
        }
        if !applying, record.directoryPlan != nil {
            record.directoryPlan?.stage = .removing
            do { try store.write(record, dir: dir) }
            catch { throw Failure.recoveryRequired(record.id) }
            return try finishDirectories(&record, dir: dir)
        }
        record.phase = applying ? .applied : .undone
        do { try store.write(record, dir: dir) }
        catch { throw Failure.recoveryRequired(record.id) }
        return record.receipt
    }

    /// The durable checkpoint proves that neither media nor index replay is needed here.
    private func finishDirectories(_ record: inout OrganizerRecord, dir: OrganizerFS.FD) throws -> Receipt {
        do {
            try record.directoryPlan?.clean(root: root(), key: rootKey)
            record.phase = .undone
            try store.write(record, dir: dir)
            return record.receipt
        } catch { throw Failure.recoveryRequired(record.id) }
    }

    /// A successful undo is durable and idempotent. Restores in reverse order, never
    /// overwriting a file that appeared later. Missing/changed files require user attention.
    public func undo(_ id: UUID) async throws -> Receipt {
        guard await authorized() else { throw Failure.unauthorized }
        let (result, changed) = try reverse(id, recovering: false)
        if changed { await didFinish?(result) }; return result
    }

    /// Explicitly resolves a write-ahead transaction interrupted by a process exit or I/O
    /// failure. Only rolls back safely identifiable prior moves; never completes new forward moves.
    public func recover(_ id: UUID) async throws -> Receipt {
        guard await authorized() else { throw Failure.unauthorized }
        let (result, changed) = try reverse(id, recovering: true)
        if changed { await didFinish?(result) }; return result
    }
    private func reverse(_ id: UUID, recovering: Bool) throws -> (Receipt, Bool) {
        try store.withLock(create: false) { dir in
            let f = try root()
            var record = try store.read(id, key: rootKey, dir: dir)
            if record.phase == .undone || (recovering && record.phase == .applied) { return (record.receipt, false) }
            try checkScope(record.receipt.entries)
            if recovering, let stage = record.directoryPlan?.stage, stage == .preparing || stage == .removing {
                return (try finishDirectories(&record, dir: dir), stage == .removing)
            }
            if recovering && (record.phase == .indexingApply || record.phase == .indexingUndo) {
                let applying = record.phase == .indexingApply
                guard try record.steps.allSatisfy({ try position($0, root: f) == (applying ? .moved : .original) }) else { throw Failure.changed }
                return (try finish(&record, applying: applying, dir: dir), true)
            }
            guard recovering ? (record.phase == .applying || record.phase == .undoing)
                  : (record.phase == .applied || record.phase == .indexingApply) else { throw Failure.wrongState }
            // Validate the entire batch before touching any file. Never guess about a conflict.
            let positions = try record.steps.map { try position($0, root: f) }
            if !recovering && !positions.allSatisfy({ $0 == .moved }) { throw Failure.changed }
            record.phase = .undoing; try store.write(record, dir: dir)
            do {
                for i in record.steps.indices.reversed() where positions[i] == .moved {
                    try OrganizerFS.move(record.steps[i], backwards: true, root: f, key: rootKey)
                    try afterMove?(i + 1)
                }
            } catch { throw Failure.recoveryRequired(record.id) }
            return (try finish(&record, applying: false, dir: dir), true)
        }
    }

    /// Include interrupted batches, but only files still positively identified in quarantine.
    /// Restoring is a separate, whole-transaction undo or recovery. Never enumerate user files.
    public func quarantineItems() async throws -> [QuarantineItem] {
        if registerOnRun != nil { return [] }
        guard await authorized() else { throw Failure.unauthorized }
        let f = try root(), quarantine: OrganizerFS.FD
        do { quarantine = try OrganizerFS.privateDirectory(f, OrganizerFS.trash, create: false) }
        catch Failure.notFound { return [] }
        let key = OrganizerFS.Key(try OrganizerFS.info(quarantine))
        var opened = false
        do {
            return try store.withLock(create: false) { dir in
                opened = true
                var result: [QuarantineItem] = []
                try store.forEachRecord(rootKey, in: dir) { record in
                    guard record.action == .trash, record.phase != .undone else { return }
                    do { try checkScope(record.receipt.entries) }
                    catch Failure.unauthorized { return } // one out-of-scope transaction, not the entire list
                    for step in record.steps where step.toParent == key {
                        let name = String(step.to.dropFirst(OrganizerFS.trash.count + 1))
                        // Ignore an invalid leaf, not a failure to open storage or read its journal.
                        do {
                            guard try OrganizerFS.stamp(quarantine, name, device: rootKey.device) == step.file else { continue }
                        } catch Failure.notRegularFile, Failure.ambiguousPlan, Failure.changed, Failure.notFound, Failure.unsafePath {
                            continue
                        }
                        result.append(.init(transactionID: record.id, originalPath: step.from,
                                            created: record.created, phase: record.phase))
                    }
                }
                return result.sorted { ($0.created, $0.transactionID.uuidString) > ($1.created, $1.transactionID.uuidString) }
            }
        } catch Failure.notFound where !opened { return [] }
    }

    /// Safe at startup: opening history never changes any file or replays an action.
    public func history() async throws -> [Receipt] {
        if registerOnRun != nil { return [] }
        guard await authorized() else { throw Failure.unauthorized }
        var opened = false
        do {
            return try store.withLock(create: false) { dir in
                opened = true
                return try store.receipts(rootKey, in: dir)
                    .sorted { ($0.created, $0.id.uuidString) > ($1.created, $1.id.uuidString) }
            }
        } catch Failure.notFound where !opened { return [] }
    }
}
