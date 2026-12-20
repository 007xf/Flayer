import Foundation
import Combine
import CryptoKit
import Darwin

public struct PlaybackSkipRange: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var start: Double
    public var end: Double
    public init(id: UUID = UUID(), start: Double, end: Double) { self.id = id; self.start = start; self.end = end }
}

public struct PlaybackRangeSettings: Codable, Equatable, Sendable {
    public var enabled = false
    public var introSeconds: Double = 0
    public var outroSeconds: Double = 0
    public var ranges: [PlaybackSkipRange] = []
    public init(enabled: Bool = false, introSeconds: Double = 0, outroSeconds: Double = 0, ranges: [PlaybackSkipRange] = []) {
        self.enabled = enabled; self.introSeconds = introSeconds; self.outroSeconds = outroSeconds; self.ranges = ranges
    }
}

public struct PlaybackABPreset: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var title: String
    public var start: Double
    public var end: Double
    public init(id: UUID = UUID(), title: String, start: Double, end: Double) {
        self.id = id; self.title = title; self.start = start; self.end = end
    }
}

public enum PlaybackRangeStatus: Equatable, Sendable {
    case disabled, ready, sourceChanged, unavailable(String)
}

/// Persistent settings are scoped to safe media identity AND file metadata.
/// No source URL, request header or derived stream URL is written to this store.
@MainActor public final class PlaybackRangeController: ObservableObject {
    public nonisolated static var defaultStorageURL: URL {
        FlayerStorageLocations.applicationSupport.appendingPathComponent("PlaybackRanges/01 播放区间.json")  // l10n-ignore
    }
    @Published public private(set) var status: PlaybackRangeStatus = .disabled
    @Published public private(set) var revision: UInt64 = 0
    @Published public private(set) var lastSkipTarget: Double?
    public private(set) var automaticSeekCount = 0
    public private(set) var storageError: FlayerError?
    private weak var owner: PlaybackCoordinator?
    private var storageURL: URL?
    private struct Fingerprint: Codable, Equatable {
        let bytes: UInt64, modified: UInt64, inode: UInt64, device: UInt64
    }
    private struct Identity {
        let sourceHash: String, key: String
        let fingerprint: Fingerprint?
    }
    private struct Record: Codable {
        var sourceHash: String
        var fingerprint: Fingerprint?
        var settings = PlaybackRangeSettings()
        var presets: [PlaybackABPreset] = []
    }
    private struct Store: Codable { var version = 1; var records: [String: Record] = [:] }
    private struct ResolvedRange { var ids: Set<String>; var start: Double; var end: Double }
    private var store = Store()
    private var cachedIdentity: Identity?
    private var cachedGeneration: UInt64?
    private var cachedSource: URL?
    private var observedKey: String?
    private var observedGeneration: UInt64?
    private var fired: Set<String> = []
    private var previousPosition: Double?
    private static let maximumBytes = 4 * 1024 * 1024

    public init(owner: PlaybackCoordinator, storageURL: URL? = PlaybackRangeController.defaultStorageURL) {
        self.owner = owner
        self.storageURL = storageURL
        reloadConfiguredStore() // Initial attachment is not an edit or a privacy transition.
    }

    /// Enter a clean, memory-only session when recording is turned off. Reopening
    /// the persistent store must never promote edits made during a private session.
    func setStorageURL(_ newURL: URL?) {
        guard storageURL != newURL else { return }
        storageURL = newURL
        reloadConfiguredStore()
        cachedIdentity = nil; cachedGeneration = nil; cachedSource = nil
        observedKey = nil; observedGeneration = nil
        rearm(); setStatus(.disabled); revision &+= 1
    }

    private func reloadConfiguredStore() {
        store = Store(); storageError = nil
        if let storageURL {
            do { store = try Self.readStore(storageURL) }
            catch { storageError = Self.failure(FL("播放区间存储无法安全读取；已停止写入，请修复文件或选择新的存储位置")) }
        }
    }

    public func settings() -> PlaybackRangeSettings {
        do {
            let identity = try currentIdentity()
            guard let record = matchingRecord(identity) else {
                setStatus(store.records.values.contains(where: { $0.sourceHash == identity.sourceHash }) ? .sourceChanged : .disabled)
                return .init()
            }
            setStatus(record.settings.enabled ? .ready : .disabled)
            return record.settings
        } catch { setStatus(.unavailable(FL("当前媒体没有可安全保存的区间身份"))); return .init() }
    }
    public func presets() -> [PlaybackABPreset] {
        guard let identity = try? currentIdentity() else { return [] }
        return matchingRecord(identity)?.presets ?? []
    }
    public func updateSettings(_ settings: PlaybackRangeSettings) throws {
        let identity = try currentIdentity()
        try Self.validate(settings, duration: owner?.model.duration)
        var updated = store
        var record = updated.records[identity.key] ?? Record(sourceHash: identity.sourceHash, fingerprint: identity.fingerprint)
        record.settings = settings; updated.records[identity.key] = record
        try commit(updated, key: identity.key, field: .settings)
        rearm(); setStatus(settings.enabled ? .ready : .disabled)
    }
    public func saveABPreset(_ preset: PlaybackABPreset) throws {
        try Self.validate(preset, duration: owner?.model.duration)
        let identity = try currentIdentity()
        var updated = store
        var record = updated.records[identity.key] ?? Record(sourceHash: identity.sourceHash, fingerprint: identity.fingerprint)
        if let index = record.presets.firstIndex(where: { $0.id == preset.id }) { record.presets[index] = preset }
        else {
            guard record.presets.count < 128 else { throw Self.failure(FL("每个媒体最多保存128个区间预设")) }
            record.presets.append(preset)
        }
        updated.records[identity.key] = record; try commit(updated, key: identity.key, field: .presets)
    }
    public func removeABPreset(_ id: UUID) throws {
        let identity = try currentIdentity()
        guard var record = store.records[identity.key] else { return }
        record.presets.removeAll { $0.id == id }
        var updated = store; updated.records[identity.key] = record; try commit(updated, key: identity.key, field: .presets)
    }
    /// Validates every item before the single atomic replacement. Editing the
    /// preset list does not clear an unrelated currently active playback loop.
    public func replaceABPresets(_ presets: [PlaybackABPreset]) throws {
        guard presets.count <= 128, Set(presets.map(\.id)).count == presets.count else {
            throw Self.failure(FL("循环预设不能有重复标识，且一次最多保存128项"))
        }
        for preset in presets { try Self.validate(preset,duration:owner?.model.duration) }
        let identity = try currentIdentity()
        var record = matchingRecord(identity) ?? Record(sourceHash:identity.sourceHash,fingerprint:identity.fingerprint)
        record.presets = presets
        var updated = store; updated.records[identity.key] = record
        try commit(updated,key:identity.key,field:.presets)
    }
    @discardableResult public func applyABPreset(_ id: UUID) async throws -> FlayerABLoop {
        guard let owner, eligible(owner), let preset = presets().first(where: { $0.id == id }) else {
            throw Self.failure(FL("当前媒体不可定位、正在直播，或区间预设已失效"))
        }
        try Self.validate(preset, duration: owner.model.duration)
        let generation = owner.generation
        let loop = FlayerABLoop(start: preset.start, end: preset.end)
        owner.seek(.absolute(preset.start)); owner.setABLoop(loop)
        for _ in 0..<200 {
            try Task.checkCancellation()
            guard owner.generation == generation else { throw CancellationError() }
            if owner.model.abLoop == loop { return loop }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        throw Self.failure(FL("播放内核未确认区间循环，请重试"))
    }

    /// Call after a native model update. A failed/stalled seek is issued once per
    /// interval; it is rearmed only by a new source/settings or an explicit rewind.
    @discardableResult public func onPlaybackUpdate() -> Double? {
        guard let owner, eligible(owner), owner.model.phase == .playing else { return nil }
        // Capture jobs use the same media position. An automatic seek must not
        // invalidate a recording, its pending export, or a frame export.
        guard !owner.captureService.hasActiveJobs else { return nil }
        // A deliberate A-B loop takes precedence over automatic skip rules.
        if let a = owner.model.abLoop.start, let b = owner.model.abLoop.end, b > a { return nil }
        guard let identity = try? currentIdentity() else { return nil }
        if observedKey != identity.key || observedGeneration != owner.generation {
            rearm(); observedKey = identity.key; observedGeneration = owner.generation
        }
        let position = owner.model.position
        guard position.isFinite, position >= 0 else { return nil }
        if let previousPosition, position + 0.5 < previousPosition { fired.removeAll() }
        self.previousPosition = position
        let settings = settings()
        guard settings.enabled, let ranges = try? Self.resolved(settings, duration: owner.model.duration),
              let range = ranges.first(where: { position >= $0.start && position < $0.end }),
              range.ids.isDisjoint(with: fired) else { return nil }
        fired.formUnion(range.ids); lastSkipTarget = range.end; automaticSeekCount += 1
        owner.seek(.absolute(range.end))
        return range.end
    }

    /// Pure interval calculation, with the same strict validation as persistence.
    public static func targetToSkip(position: Double, duration: Double?, settings: PlaybackRangeSettings) throws -> Double? {
        guard position.isFinite, position >= 0 else { throw failure(FL("播放位置无效")) }
        guard settings.enabled else { return nil }
        return try resolved(settings, duration: duration).first(where: { position >= $0.start && position < $0.end })?.end
    }
    public static func validate(_ settings: PlaybackRangeSettings, duration: Double? = nil) throws {
        _ = try resolved(settings, duration: duration)
    }
    private func eligible(_ owner: PlaybackCoordinator) -> Bool {
        owner.model.capabilities.canSeek && owner.model.live == nil && owner.model.media?.isLive != true && owner.model.media != nil
    }
    private func rearm() { fired.removeAll(); previousPosition = nil; lastSkipTarget = nil }
    private func setStatus(_ value: PlaybackRangeStatus) { if status != value { status = value } }
    private func matchingRecord(_ identity: Identity) -> Record? {
        guard let record = store.records[identity.key], record.sourceHash == identity.sourceHash,
              record.fingerprint == identity.fingerprint else { return nil }
        return record
    }
    private func currentIdentity() throws -> Identity {
        guard let owner, owner.model.media != nil, owner.model.live == nil, owner.model.media?.isLive != true,
              let source = owner.originalSource, let safe = MediaPersistence.source(source) else {
            throw Self.failure(FL("仅支持本地媒体与可安全保存的公开网页身份"))
        }
        if cachedGeneration == owner.generation, cachedSource == safe.url, let cachedIdentity { return cachedIdentity }
        let canonical = safe.url.isFileURL ? safe.url.resolvingSymlinksInPath().standardizedFileURL : safe.url
        guard canonical != storageURL?.resolvingSymlinksInPath().standardizedFileURL else { throw Self.failure(FL("播放区间存储不能与媒体源文件相同")) }
        let sourceHash = Self.digest(canonical.absoluteString)
        let fingerprint: Fingerprint?
        if canonical.isFileURL {
            let attributes = try FileManager.default.attributesOfItem(atPath: canonical.path)
            guard let size = (attributes[.size] as? NSNumber)?.uint64Value,
                  let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate else { throw Self.failure(FL("媒体元数据不可用")) }
            fingerprint = .init(bytes: size, modified: modified.bitPattern,
                inode: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0,
                device: (attributes[.systemNumber] as? NSNumber)?.uint64Value ?? 0)
        } else { fingerprint = nil }
        let suffix = fingerprint.map { "\($0.bytes)|\($0.modified)|\($0.inode)|\($0.device)" } ?? "public-page"
        let identity = Identity(sourceHash: sourceHash, key: Self.digest(sourceHash + "|" + suffix), fingerprint: fingerprint)
        cachedIdentity = identity; cachedGeneration = owner.generation; cachedSource = safe.url
        return identity
    }
    private static func resolved(_ settings: PlaybackRangeSettings, duration: Double?) throws -> [ResolvedRange] {
        guard settings.introSeconds.isFinite, settings.outroSeconds.isFinite,
              (0...86400).contains(settings.introSeconds), (0...86400).contains(settings.outroSeconds),
              settings.ranges.count <= 256, Set(settings.ranges.map(\.id)).count == settings.ranges.count else { throw failure(FL("跳过范围参数无效")) }
        let duration = duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        if let duration {
            guard settings.introSeconds < duration,
                  settings.introSeconds + settings.outroSeconds < duration else { throw failure(FL("片头与片尾不能覆盖整个媒体")) }
        }
        var values: [ResolvedRange] = []
        if settings.introSeconds > 0 { values.append(.init(ids:["intro"],start:0,end:settings.introSeconds)) }
        for range in settings.ranges {
            guard range.start.isFinite, range.end.isFinite, range.start >= 0, range.end > range.start, range.end <= 86400 else { throw failure(FL("跳过区间必须是有效的正向时间范围")) }
            values.append(.init(ids:[range.id.uuidString],start:range.start,end:range.end))
        }
        if settings.outroSeconds > 0, let duration {
            guard settings.outroSeconds < duration else { throw failure(FL("片尾跳过长度不能覆盖整个媒体")) }
            values.append(.init(ids:["outro"],start:duration-settings.outroSeconds,end:duration))
        }
        values.sort { $0.start == $1.start ? $0.end < $1.end : $0.start < $1.start }
        var merged: [ResolvedRange] = []
        for value in values {
            guard duration.map({ value.end <= $0 && value.start < $0 }) ?? true else { throw failure(FL("跳过区间超出当前媒体时长")) }
            if let previous = merged.last {
                guard value.start >= previous.end else { throw failure(FL("跳过区间不能重叠，也不能与片头或片尾冲突")) }
                if value.start == previous.end {
                    merged[merged.count-1].end = value.end; merged[merged.count-1].ids.formUnion(value.ids); continue
                }
            }
            merged.append(value)
        }
        return merged
    }
    private static func validate(_ preset: PlaybackABPreset, duration: Double?) throws {
        let title = preset.title.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !title.isEmpty, title.count <= 160, !title.contains("://"),
              !title.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              preset.start.isFinite, preset.end.isFinite, preset.start >= 0, preset.end > preset.start, preset.end <= 86400,
              duration.map({ !$0.isFinite || $0 <= 0 || preset.end <= $0 }) ?? true else { throw failure(FL("循环预设名称或时间范围无效")) }
    }
    private enum ChangedField { case settings, presets }
    private func commit(_ candidate: Store, key: String, field: ChangedField) throws {
        guard storageError == nil else { throw storageError! }
        guard let change = candidate.records[key] else { throw Self.failure(FL("缺少待保存的区间记录")) }
        var updated = store
        // Reload under a private nonblocking advisory lock: two player windows
        // must not overwrite each other's media/settings with stale snapshots.
        var lockFD: Int32 = -1
        if let storageURL {
            try Self.prepareDirectory(storageURL.deletingLastPathComponent())
            let lock = storageURL.deletingLastPathComponent().appendingPathComponent(".range-store.lock")
            lockFD = lock.path.withCString { Darwin.open($0,O_RDWR | O_CREAT | O_NOFOLLOW,mode_t(S_IRUSR | S_IWUSR)) }
            guard lockFD >= 0 else { throw Self.failure(FL("无法打开区间存储锁")) }
            guard flock(lockFD,LOCK_EX | LOCK_NB) == 0 else { close(lockFD); throw Self.failure(FL("另一个窗口正在保存播放区间，请稍后重试")) }
            do { updated = try Self.readStore(storageURL) }
            catch { _ = flock(lockFD,LOCK_UN); close(lockFD); throw error }
        }
        defer { if lockFD >= 0 { _ = flock(lockFD,LOCK_UN); close(lockFD) } }
        var record = updated.records[key] ?? Record(sourceHash:change.sourceHash,fingerprint:change.fingerprint)
        guard record.sourceHash == change.sourceHash, record.fingerprint == change.fingerprint else { throw Self.failure(FL("区间存储的媒体身份冲突")) }
        switch field { case .settings: record.settings = change.settings; case .presets: record.presets = change.presets }
        updated.records[key] = record
        guard updated.records.count <= 1024 else { throw Self.failure(FL("播放区间存储数量已达上限")) }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let bytes = try encoder.encode(updated)
        guard bytes.count <= Self.maximumBytes else { throw Self.failure(FL("播放区间存储超过大小限制")) }
        if let storageURL { try Self.write(bytes, to: storageURL) }
        store = updated; revision &+= 1
    }
    private static func readStore(_ url: URL) throws -> Store {
        guard url.isFileURL, url.pathExtension.lowercased() == "json" else { throw failure(FL("区间存储必须是本地JSON文件")) }
        guard FileManager.default.fileExists(atPath:url.path) else { return Store() }
        let attributes = try FileManager.default.attributesOfItem(atPath:url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              ((attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0o777) & 0o077 == 0,
              ((attributes[.size] as? NSNumber)?.intValue ?? Int.max) <= maximumBytes else { throw failure(FL("区间存储不是当前用户的私有文件")) }
        let store = try JSONDecoder().decode(Store.self,from:Data(contentsOf:url))
        guard store.version == 1, store.records.count <= 1024 else { throw failure(FL("区间存储版本或数量无效")) }
        for (key,record) in store.records {
            guard hexDigest(key), hexDigest(record.sourceHash), record.presets.count <= 128,
                  Set(record.presets.map(\.id)).count == record.presets.count else { throw failure(FL("区间存储记录无效")) }
            try validate(record.settings)
            for preset in record.presets { try validate(preset,duration:nil) }
        }
        return store
    }
    private static func write(_ bytes: Data, to url: URL) throws {
        guard url.isFileURL, url.pathExtension.lowercased() == "json" else { throw failure(FL("区间存储必须是本地JSON文件")) }
        let parent = url.deletingLastPathComponent(), manager = FileManager.default
        try prepareDirectory(parent)
        let temporary = parent.appendingPathComponent(".Flayer-range-"+UUID().uuidString)
        guard manager.createFile(atPath:temporary.path,contents:nil,attributes:[.posixPermissions:0o600]) else { throw failure(FL("无法创建私有区间存储")) }
        defer { try? manager.removeItem(at:temporary) }
        let file = try FileHandle(forWritingTo:temporary)
        do { try file.write(contentsOf:bytes); try file.synchronize(); try file.close() }
        catch { try? file.close(); throw error }
        let result = temporary.path.withCString { source in url.path.withCString { destination in Darwin.rename(source,destination) } }
        guard result == 0 else { throw failure(FL("无法原子保存播放区间")) }
    }
    private static func prepareDirectory(_ parent: URL) throws {
        let manager = FileManager.default
        if !manager.fileExists(atPath:parent.path) {
            try manager.createDirectory(at:parent,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        }
        let attributes = try manager.attributesOfItem(atPath:parent.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              ((attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0o777) & 0o077 == 0 else { throw failure(FL("请选择当前用户权限为700的私有存储目录")) }
    }
    private static func digest(_ text: String) -> String { SHA256.hash(data:Data(text.utf8)).map { String(format:"%02x",$0) }.joined() }
    private static func hexDigest(_ text: String) -> Bool { text.count == 64 && text.allSatisfy { $0.isHexDigit && !$0.isUppercase } }
    private static func failure(_ message: String) -> FlayerError { .init(category:.unsupportedFormat,message:message) }
}
