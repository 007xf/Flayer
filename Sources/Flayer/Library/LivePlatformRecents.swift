import Foundation

/// Which live platforms the user opened lately: platform id -> date it was last opened, and nothing else. No address, room
/// id, title or cookie is ever written. The file sits in the library's own folder beside the play history and is emptied by
/// every "clear history" action (`MediaLibrary.clearHistory`, `clearURLHistory`). Missing or corrupt files read as empty.
public struct LivePlatformRecents: Sendable {
    /// At most this many ids are kept; the oldest go first.
    public static let capacity = 32
    public static let fileName = "live-recents.json"

    public let url: URL
    public init(url: URL) { self.url = url }

    /// The file's location for a library whose database is at `databaseURL`.
    public static func fileURL(besideDatabase databaseURL: URL) -> URL {
        databaseURL.deletingLastPathComponent().appendingPathComponent(fileName)
    }

    private struct Entry: Codable, Equatable {
        var id: String
        var date: Date
    }

    private struct Payload: Codable {
        var recents: [Entry]
    }

    /// An id as the catalogue spells it: short, lower-case letters and digits (`17live`).
    static func isPlausible(id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 24 && id.utf8.allSatisfy { ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) }
    }

    private func entries() -> [Entry] {
        guard let data = try? Data(contentsOf: url), data.count <= 64 * 1024 else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let payload = try? decoder.decode(Payload.self, from: data) else { return [] }
        var seen = Set<String>()
        return payload.recents.filter { Self.isPlausible(id: $0.id) && seen.insert($0.id).inserted }
            .sorted { $0.date > $1.date }
            .prefix(Self.capacity).map { $0 }
    }

    /// Platform ids, most recently opened first.
    public func ids() -> [String] { entries().map(\.id) }

    /// Records that `id` was opened. Ids that are not in `allowed` (the supported platforms) are ignored.
    @discardableResult
    public func note(id: String, allowed: Set<String>, at date: Date = Date()) -> Bool {
        guard allowed.contains(id), Self.isPlausible(id: id) else { return false }
        var list = entries().filter { $0.id != id }
        list.insert(Entry(id: id, date: date), at: 0)
        return write(Array(list.sorted { $0.date > $1.date }.prefix(Self.capacity)))
    }

    /// Empties the store: the file is removed.
    public func clear() {
        try? clearChecked()
    }

    func clearChecked() throws {
        do { try FileManager.default.removeItem(at: url) }
        catch let e as CocoaError where e.code == .fileNoSuchFile { }
    }

    private func write(_ list: [Entry]) -> Bool {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(Payload(recents: list)) else { return false }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            // Created owner-only from the start (no moment with default permissions), then moved over the old file.
            let temp = url.deletingLastPathComponent().appendingPathComponent(".\(Self.fileName).\(UUID().uuidString).tmp")
            guard FileManager.default.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return false }
            if rename(temp.path, url.path) != 0 {
                try? FileManager.default.removeItem(at: temp)
                return false
            }
            return true
        } catch {
            return false
        }
    }
}
