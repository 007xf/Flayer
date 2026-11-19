import Foundation

/// What the user changed for one output device. A device appears in the memory only when something here is set.
public struct AudioDeviceMemoryEntry: Codable, Equatable, Sendable {
    /// The name the device had when the user last changed something: only for showing the list (the key is the UID).
    public var name: String?
    /// The user's correction of the automatic class. nil: follow the automatic recognition.
    public var classOverride: AudioDeviceClass?
    /// Device delay in seconds, in the sign of mpv's `audio-delay` (positive delays the sound). nil: none (0).
    public var delayOffset: Double?
    /// Headphone surround on this device: nil follows the global setting.
    public var surroundOverride: Bool?
    /// The class the automatic recognition gave when the user last changed something, only for showing the list of remembered devices
    /// (a device that is not connected cannot be recognised). Not a user choice: it does not keep an entry alive.
    public var recognisedClass: AudioDeviceClass?
    /// Write order: the memory gives every write a number larger than any stored one, so the entry with the smallest number is the
    /// least recently written (it is evicted first when the memory is full). 0 for a record written before this field existed.
    public var stamp: Int = 0
    /// The largest stamp accepted when reading a stored record, so that the next write (largest stamp plus one) cannot overflow.
    /// A value above it (a corrupt or hand-edited file) is read as this value.
    public static let maxStamp = Int.max / 2

    public init(name: String? = nil, classOverride: AudioDeviceClass? = nil, delayOffset: Double? = nil, surroundOverride: Bool? = nil,
                recognisedClass: AudioDeviceClass? = nil) {
        self.name = name; self.classOverride = classOverride; self.delayOffset = delayOffset; self.surroundOverride = surroundOverride
        self.recognisedClass = recognisedClass
    }

    /// Nothing the user changed: the device is not worth remembering.
    var isEmpty: Bool { classOverride == nil && delayOffset == nil && surroundOverride == nil }

    fileprivate var withoutStamp: AudioDeviceMemoryEntry { var e = self; e.stamp = 0; return e }

    private enum CodingKeys: String, CodingKey { case name, classOverride, delayOffset, surroundOverride, recognisedClass, stamp }

    /// Every field is optional on disk and a value that cannot be read (an unknown class from a newer build, a
    /// non-number) is dropped without losing the other fields.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = ((try? c.decodeIfPresent(String.self, forKey: .name)) ?? nil).map { AudioDeviceMemory.limitedName($0) }
        stamp = min(max(0, (try? c.decodeIfPresent(Int.self, forKey: .stamp)) ?? 0), AudioDeviceMemoryEntry.maxStamp)
        classOverride = (try? c.decodeIfPresent(AudioDeviceClass.self, forKey: .classOverride)) ?? nil
        surroundOverride = (try? c.decodeIfPresent(Bool.self, forKey: .surroundOverride)) ?? nil
        recognisedClass = (try? c.decodeIfPresent(AudioDeviceClass.self, forKey: .recognisedClass)) ?? nil
        let offset = (try? c.decodeIfPresent(Double.self, forKey: .delayOffset)) ?? nil
        delayOffset = offset.flatMap { AudioDeviceMemory.normalisedOffset($0) }
    }
}

/// Per-device memory keyed by the device UID, stored outside the frozen contract. Pure value type; `AudioDeviceMemoryStore` persists it.
public struct AudioDeviceMemory: Codable, Equatable, Sendable {
    /// The largest device delay either way, in seconds.
    public static let maxOffset = 1.0
    /// Resolution of the device delay, in seconds.
    public static let offsetStep = 0.01
    /// The most devices remembered at once; past it the least recently written entry is dropped.
    public static let maxEntries = 64
    /// The longest stored display name, in Characters (a grapheme cluster is never cut).
    public static let maxNameLength = 128

    /// The name as stored: at most `maxNameLength` Characters.
    public static func limitedName(_ name: String) -> String { String(name.prefix(maxNameLength)) }

    public private(set) var entries: [String: AudioDeviceMemoryEntry] = [:]

    public init() {}

    private enum CodingKeys: String, CodingKey { case entries }

    /// An entry that cannot be read is dropped; the others survive. A file with no `entries` key is an empty memory.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let raw = (try? c.decodeIfPresent([String: Lossy].self, forKey: .entries)) ?? nil
        for (uid, lossy) in raw ?? [:] {
            if let entry = lossy.entry, !uid.isEmpty, !entry.isEmpty { entries[uid] = entry }
        }
        evictOverflow(keeping: nil)
    }

    private struct Lossy: Decodable {
        let entry: AudioDeviceMemoryEntry?
        init(from decoder: Decoder) throws { entry = try? AudioDeviceMemoryEntry(from: decoder) }
    }

    /// Rounded to 0.01 s and limited to ±`maxOffset`; nil for a value that is not a number.
    public static func normalisedOffset(_ seconds: Double) -> Double? {
        guard seconds.isFinite else { return nil }
        let limited = min(max(seconds, -maxOffset), maxOffset)
        let rounded = (limited / offsetStep).rounded() * offsetStep
        return (rounded * 100).rounded() / 100
    }

    // MARK: Reading

    public func entry(for uid: String) -> AudioDeviceMemoryEntry? { entries[uid] }
    public func isRemembered(_ uid: String) -> Bool { entries[uid] != nil }

    /// The user's class if they set one, else the automatic one.
    public func effectiveClass(automatic: AudioDeviceClass, uid: String) -> AudioDeviceClass { entries[uid]?.classOverride ?? automatic }

    /// Seconds, 0 when the user never set one for this device.
    public func delayOffset(for uid: String) -> Double { entries[uid]?.delayOffset ?? 0 }

    public func surroundOverride(for uid: String) -> Bool? { entries[uid]?.surroundOverride }

    /// For the settings list: by name, then UID.
    public var remembered: [(uid: String, entry: AudioDeviceMemoryEntry)] {
        entries.map { ($0.key, $0.value) }.sorted {
            let a = $0.1.name ?? "", b = $1.1.name ?? ""
            return a == b ? $0.0 < $1.0 : a.localizedStandardCompare(b) == .orderedAscending
        }
    }

    // MARK: Changing (each returns whether anything changed)

    @discardableResult
    public mutating func setClassOverride(_ deviceClass: AudioDeviceClass?, uid: String, name: String?, recognised: AudioDeviceClass? = nil) -> Bool {
        change(uid, name, recognised) { $0.classOverride = deviceClass }
    }

    /// 0 (or anything that rounds to 0) removes the offset. Not a number: ignored.
    @discardableResult
    public mutating func setDelayOffset(_ seconds: Double, uid: String, name: String?, recognised: AudioDeviceClass? = nil) -> Bool {
        guard let value = Self.normalisedOffset(seconds) else { return false }
        return change(uid, name, recognised) { $0.delayOffset = value == 0 ? nil : value }
    }

    @discardableResult
    public mutating func setSurroundOverride(_ enabled: Bool?, uid: String, name: String?, recognised: AudioDeviceClass? = nil) -> Bool {
        change(uid, name, recognised) { $0.surroundOverride = enabled }
    }

    /// Keeps the shown name of an already remembered device current. Never creates an entry.
    @discardableResult
    public mutating func refreshName(uid: String, name: String) -> Bool {
        let name = Self.limitedName(name)
        guard var entry = entries[uid], entry.name != name else { return false }
        entry.name = name
        entries[uid] = entry
        return true
    }

    /// Forgets one device: it goes back to automatic recognition and no offset.
    @discardableResult
    public mutating func remove(uid: String) -> Bool { entries.removeValue(forKey: uid) != nil }

    @discardableResult
    public mutating func removeAll() -> Bool {
        defer { entries = [:] }
        return !entries.isEmpty
    }

    private mutating func change(_ uid: String, _ name: String?, _ recognised: AudioDeviceClass?, _ edit: (inout AudioDeviceMemoryEntry) -> Void) -> Bool {
        guard !uid.isEmpty else { return false }
        let before = entries[uid]
        var entry = before ?? AudioDeviceMemoryEntry()
        edit(&entry)
        if entry.isEmpty {
            entries.removeValue(forKey: uid)
        } else {
            if let name, !name.isEmpty { entry.name = Self.limitedName(name) }
            if let recognised { entry.recognisedClass = recognised }
            // The write order only moves when the entry really changed.
            if entry.withoutStamp != before?.withoutStamp {
                // Stored stamps are clamped to maxStamp on load, so this cannot overflow; it saturates at maxStamp.
                entry.stamp = min((entries.values.map(\.stamp).max() ?? 0) + 1, AudioDeviceMemoryEntry.maxStamp)
            }
            entries[uid] = entry
            evictOverflow(keeping: uid)
        }
        return entries[uid]?.withoutStamp != before?.withoutStamp
    }

    /// Drops the least recently written entries (smallest stamp, then smallest UID) until `maxEntries` remain; never the one just written.
    private mutating func evictOverflow(keeping kept: String?) {
        while entries.count > Self.maxEntries {
            guard let victim = entries.filter({ $0.key != kept })
                .min(by: { ($0.value.stamp, $0.key) < ($1.value.stamp, $1.key) })?.key else { return }
            entries.removeValue(forKey: victim)
        }
    }
}

/// Keeps the memory in persistent storage. The storage is two closures so that tests use no disk and no preferences domain.
@MainActor public final class AudioDeviceMemoryStore {
    nonisolated public static let defaultsKey = "flayer.audio.devices.v1"

    public private(set) var memory: AudioDeviceMemory
    /// Called after every change that was saved.
    public var onChange: ((AudioDeviceMemory) -> Void)?
    private let save: (Data?) -> Void

    public init(load: () -> Data?, save: @escaping (Data?) -> Void) {
        self.save = save
        memory = load().flatMap { try? JSONDecoder().decode(AudioDeviceMemory.self, from: $0) } ?? AudioDeviceMemory()
    }

    public convenience init(defaults: UserDefaults = .standard, key: String = AudioDeviceMemoryStore.defaultsKey) {
        self.init(load: { defaults.data(forKey: key) }, save: { data in
            if let data { defaults.set(data, forKey: key) } else { defaults.removeObject(forKey: key) }
        })
    }

    public func setClassOverride(_ deviceClass: AudioDeviceClass?, uid: String, name: String?, recognised: AudioDeviceClass? = nil) {
        edit { $0.setClassOverride(deviceClass, uid: uid, name: name, recognised: recognised) }
    }
    public func setDelayOffset(_ seconds: Double, uid: String, name: String?, recognised: AudioDeviceClass? = nil) {
        edit { $0.setDelayOffset(seconds, uid: uid, name: name, recognised: recognised) }
    }
    public func setSurroundOverride(_ enabled: Bool?, uid: String, name: String?, recognised: AudioDeviceClass? = nil) {
        edit { $0.setSurroundOverride(enabled, uid: uid, name: name, recognised: recognised) }
    }
    public func refreshName(uid: String, name: String) { edit { $0.refreshName(uid: uid, name: name) } }
    public func remove(uid: String) { edit { $0.remove(uid: uid) } }
    public func removeAll() { edit { $0.removeAll() } }

    private func edit(_ change: (inout AudioDeviceMemory) -> Bool) {
        var next = memory
        guard change(&next) else { return }
        memory = next
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        // An empty memory removes the stored value: nothing is kept for a user who never changed anything.
        save(next.entries.isEmpty ? nil : try? encoder.encode(next))
        onChange?(next)
    }
}
