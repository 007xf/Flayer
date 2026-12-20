import Foundation

// v1 only stores a closed rule tree. There is no predicate string, script, source URL or resolved membership.
enum SmartPlaylistKind: String, Codable, Sendable { case audio, video }
enum SmartPlaylistWatch: String, Codable, Sendable {
    case unwatched, watched, neverPlayed, inProgress
}
indirect enum SmartPlaylistRule: Codable, Equatable, Sendable {
    case all([Self]), any([Self])
    case durationLessThan(seconds: Int), durationAtLeast(seconds: Int)
    case addedWithin(days: Int), playedWithin(days: Int)
    case kind(SmartPlaylistKind), watch(SmartPlaylistWatch)

    static let maxBytes = 16_384
    static let maxNodes = 32
    static let maxDepth = 5

    // Reject deep hostile/corrupt serialized settings before Swift's recursive Decodable path.
    // Escaped quotes and braces inside strings are data; JSONDecoder still validates full syntax and types.
    static func decodeStored(_ data: Data) throws -> Self {
        guard !data.isEmpty, data.count <= maxBytes else { throw SmartPlaylistError.corruptDefinition }
        var nesting = 0, string = false, escaped = false
        for byte in data {
            if string {
                if escaped { escaped = false }
                else if byte == 92 { escaped = true }
                else if byte == 34 { string = false }
            } else {
                if byte == 34 { string = true }
                else if byte == 123 || byte == 91 {
                    nesting += 1
                    guard nesting <= 3 * maxDepth + 3 else { throw SmartPlaylistError.corruptDefinition }
                } else if byte == 125 || byte == 93 {
                    nesting -= 1
                    guard nesting >= 0 else { throw SmartPlaylistError.corruptDefinition }
                }
            }
        }
        guard nesting == 0, !string, let decoded = try? JSONDecoder().decode(Self.self, from: data),
              (try? decoded.compile(asOf: 0)) != nil else { throw SmartPlaylistError.corruptDefinition }
        return decoded
    }

    struct Compiled {
        var sql: String
        var bindings: [SQLiteValue]
        var usesHistory: Bool
    }

    /// Identifiers, expressions and boolean operators are program constants. Every operand is bound.
    /// Validate before encoding as well as after decoding (so a caller cannot submit an unbounded tree).
    func compile(asOf: Double) throws -> Compiled {
        guard asOf.isFinite else { throw SmartPlaylistError.invalidRule }
        var count = 0
        func visit(_ node: Self, _ depth: Int) throws -> Compiled {
            count += 1
            guard count <= Self.maxNodes, depth <= Self.maxDepth else { throw SmartPlaylistError.invalidRule }
            func group(_ children: [Self], join: String) throws -> Compiled {
                guard (1...Self.maxNodes).contains(children.count) else { throw SmartPlaylistError.invalidRule }
                let parts = try children.map { try visit($0, depth + 1) }
                return .init(sql: "(" + parts.map(\.sql).joined(separator: join) + ")",
                             bindings: parts.flatMap(\.bindings), usesHistory: parts.contains(where: \.usesHistory))
            }
            func duration(_ seconds: Int, comparison: String) throws -> Compiled {
                guard (1...31_536_000).contains(seconds) else { throw SmartPlaylistError.invalidRule }
                return .init(sql: "(typeof(m.duration) IN ('integer','real') AND m.duration > 0 AND m.duration <= ? AND m.duration \(comparison) ?)",
                             bindings: [.real(.greatestFiniteMagnitude), .integer(Int64(seconds))],
                             usesHistory: false)
            }
            func recent(_ days: Int, column: String, history: Bool) throws -> Compiled {
                guard (1...3_650).contains(days) else { throw SmartPlaylistError.invalidRule }
                return .init(sql: "(\(column) > 0 AND \(column) BETWEEN ? AND ?)",
                             bindings: [.real(asOf - Double(days) * 86_400), .real(asOf)], usesHistory: history)
            }
            switch node {
            case .all(let children): return try group(children, join: " AND ")
            case .any(let children): return try group(children, join: " OR ")
            case .durationLessThan(let seconds): return try duration(seconds, comparison: "<")
            case .durationAtLeast(let seconds): return try duration(seconds, comparison: ">=")
            case .addedWithin(let days): return try recent(days, column: "m.date_added", history: false)
            case .playedWithin(let days): return try recent(days, column: "m.last_played", history: true)
            case .kind(let kind):
                // 'media.kind' is generally a source kind (file/url), not audio vs video.
                let classification = """
                CASE WHEN m.width > 0 OR m.height > 0 OR m.video_codec <> '' THEN 'video'
                     WHEN m.audio_codec <> '' THEN 'audio' ELSE flayer_smart_kind(m.path) END
                """
                return .init(sql: "(\(classification) = ?)", bindings: [.text(kind.rawValue)], usesHistory: false)
            case .watch(let state):
                let clause: String
                switch state {
                case .watched: clause = "m.watched <> 0"
                case .unwatched: clause = "m.watched = 0"
                case .neverPlayed:
                    clause = "m.watched = 0 AND m.play_count = 0 AND m.last_played IS NULL AND m.resume_position <= 0"
                case .inProgress: clause = "m.watched = 0 AND m.resume_position > 0"
                }
                return .init(sql: "(\(clause))", bindings: [], usesHistory: true)
            }
        }
        return try visit(self, 1)
    }
}

/// These are separate catalogs. An opted-in cloud account never matches another owner or provider with the same file ID.
enum SmartPlaylistScope: Equatable, Sendable {
    case local
    case cloud(CloudAccountReference)

    func validatedKey() throws -> String {
        switch self {
        case .local: return "local"
        case .cloud(let ref):
            guard CloudAccountReference.sanitized([ref]) == [ref] else { throw SmartPlaylistError.invalidScope }
            return ref.service.providerKey + "/" + ref.key
        }
    }
}

enum SmartPlaylistPrivacy: Equatable, Sendable { case standard, historyOff, privateSession }
struct SmartPlaylistAccess: Equatable, Sendable {
    let scope: SmartPlaylistScope
    let privacy: SmartPlaylistPrivacy
    // The owner increments this generation after account/session/privacy transitions, including switching away and back.
    var generation: UInt64 = 0
}
enum SmartPlaylistError: Error, Equatable {
    case invalidName, invalidRule, invalidScope, invalidPage, staleCursor, scopeChanged, privacyRestricted
    case duplicateName, capacity, notFound, revisionConflict, corruptDefinition, databaseUnavailable, cancelled
}
struct SmartPlaylistSummary: Equatable, Identifiable, Sendable {
    let id: UUID
    let name: String
    let revision: Int64
}
struct SmartPlaylistDefinition: Equatable, Sendable {
    let summary: SmartPlaylistSummary
    let rule: SmartPlaylistRule
}
/// The stable library row ID is the playback selection key, not the ephemeral UUID of an opened MediaSource.
struct SmartPlaylistMatch: Equatable, Identifiable, Sendable {
    let id: Int64
    let title: String
    let duration: Double?
}
struct SmartPlaylistPage: Sendable {
    let items: [SmartPlaylistMatch]
    let next: SmartPlaylistCursor?
}
enum SmartPlaylistChange: Equatable, Sendable {
    // Hints are coalesced. On any hint invalidate cached results and ask for page one.
    case refresh, libraryChanged, definitionsChanged
}
