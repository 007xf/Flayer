import CryptoKit
import Foundation
import FlayerDomainRules

/// Explicit rules are origin-scoped. The opt-in automatic pass uses an ephemeral origin
/// scope, never persists it, and never treats a CDN or duration change alone as evidence.
public struct VodHLSRules: Equatable, Sendable {
    public let origin: URL
    public let honorTimedCuePairs: Bool
    fileprivate(set) var automaticThresholds: VodHLSAutomaticThresholds?

    static func automatic(for url: URL, thresholds: VodHLSAutomaticThresholds) throws -> Self {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.user == nil, components.password == nil, components.fragment == nil
        else { throw VodPlayerError.invalidRule }
        components.path = ""; components.query = nil
        guard let origin = components.url else { throw VodPlayerError.invalidRule }
        var rule = try Self(authorizedOrigin: origin)
        rule.automaticThresholds = thresholds
        return rule
    }

    /// Only hashes of user-entered paths are kept. No segment, stream or signed URL is persisted.
    fileprivate(set) var pathHashes: Set<String>
    public var exactAdSegmentCount: Int { pathHashes.count }
    fileprivate static func digest(_ path: String) -> String {
        let digits = Array("0123456789abcdef".utf8)
        var out: [UInt8] = []; out.reserveCapacity(64)
        for byte in SHA256.hash(data: Data(path.utf8)) {
            out.append(digits[Int(byte >> 4)]); out.append(digits[Int(byte & 15)])
        }
        return String(decoding: out, as: UTF8.self)
    }
    func matchesPath(_ path: String) -> Bool { !pathHashes.isEmpty && pathHashes.contains(Self.digest(path)) }
    struct Stored: Codable { let origin: URL; let honorTimedCuePairs: Bool; let hashes: [String] }
    var stored: Stored { .init(origin: origin, honorTimedCuePairs: honorTimedCuePairs, hashes: pathHashes.sorted()) }
    init(stored r: Stored) throws {
        try self.init(authorizedOrigin: r.origin, honorTimedCuePairs: r.honorTimedCuePairs)
        guard r.hashes.count <= 256, r.hashes.allSatisfy({ s in s.utf8.count == 64 && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }) else {
            throw VodPlayerError.invalidRule
        }
        pathHashes = Set(r.hashes)
    }
    public init(authorizedOrigin: URL, honorTimedCuePairs: Bool = false, exactAdSegmentPaths: Set<String> = []) throws {
        guard let c = URLComponents(url: authorizedOrigin, resolvingAgainstBaseURL: false),
              let scheme = c.scheme?.lowercased(), ["http","https"].contains(scheme),
              c.host?.isEmpty == false, c.user == nil, c.password == nil, c.query == nil, c.fragment == nil,
              (c.path == "/" || c.path.isEmpty), c.port.map({ (1...65535).contains($0) }) ?? true,
              exactAdSegmentPaths.count <= 256,
              exactAdSegmentPaths.allSatisfy({ $0.hasPrefix("/") && !$0.hasPrefix("//") && !$0.contains("?")
                  && !$0.contains("#") && !$0.contains("\\") && $0.utf8.count <= 2048
                  && !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) })
        else { throw VodPlayerError.invalidRule }
        origin = authorizedOrigin; self.honorTimedCuePairs = honorTimedCuePairs; self.pathHashes = Set(exactAdSegmentPaths.map(Self.digest))
    }
    func admits(_ url: URL) -> Bool {
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false), c.user == nil, c.password == nil, c.fragment == nil,
              let scheme = c.scheme?.lowercased(), scheme == origin.scheme?.lowercased(), c.host?.lowercased() == origin.host?.lowercased() else { return false }
        let defaultPort = scheme == "https" ? 443 : 80
        return (c.port ?? defaultPort) == (origin.port ?? defaultPort)
    }
}
public enum VodHLSDisposition: String, Sendable { case unchanged, unsupported, ambiguous, noProgramme, edited }
public struct VodHLSPart: Equatable, Sendable {
    public let playlist: Data
    public let duration: Double
    public let sourceStart: Double
    public let firstSequence: Int64
}
public struct VodHLSRendition: Sendable {
    public let disposition: VodHLSDisposition
    /// Empty means use the original URL unchanged; do not play an empty substitute.
    public let parts: [VodHLSPart]
    public let skippedSegments: Int
    public let sourceDuration: Double
    /// Pure dual-clock mapping rules derived from `parts` and `sourceDuration`.
    public let clockRules: VodClockRules
    private let effectiveSourceEnd: Double
    private let totalProgrammeDuration: Double

    public init(
        disposition: VodHLSDisposition,
        parts: [VodHLSPart],
        skippedSegments: Int,
        sourceDuration: Double
    ) {
        self.disposition = disposition
        self.parts = parts
        self.skippedSegments = skippedSegments
        self.sourceDuration = sourceDuration

        let spans = parts.compactMap { VodProgrammeSpan(sourceStart: $0.sourceStart, duration: $0.duration) }
        let maxPartEnd = spans.map(\.sourceEnd).max() ?? 0
        let finiteDuration = (sourceDuration.isFinite && sourceDuration > 0) ? sourceDuration : 0
        let boundedEnd = max(finiteDuration, maxPartEnd)
        let rules = VodClockRules(keptSpans: spans, sourceDuration: boundedEnd)

        self.clockRules = rules
        self.effectiveSourceEnd = boundedEnd
        self.totalProgrammeDuration = spans.isEmpty ? 0 : rules.programmeDuration(sourceDuration: boundedEnd)
    }

    /// Convert stable, original-title seconds to the edited player clock. Inside a removed interval starts at the next programme segment.
    public func playerTime(for source: Double) -> Double {
        guard !parts.isEmpty, source.isFinite else { return source }
        return clockRules.boundedProgrammeTime(forSourceTime: source, sourceDuration: effectiveSourceEnd)
    }

    public func sourceTime(for player: Double) -> Double {
        guard !parts.isEmpty, player.isFinite else { return player }
        if player >= totalProgrammeDuration {
            return sourceDuration
        }
        return clockRules.boundedSourceTime(forProgrammeTime: player, sourceDuration: effectiveSourceEnd)
    }
}
enum VodHLSEditor {
    public static let maximumBytes = 1_048_576
    private struct Segment {
        let start: Double; let url: URL; let info: String; let duration: Double; let disc: Int64; var excluded: Bool
    }
    /// The classifier compares whole groups between two discontinuities. A candidate must
    /// occupy a distinct, explicitly ad-labelled directory or a distinct ad-labelled host.
    /// Arbitrary CDN switches, title fragments in file names, short scenes and query text
    /// do not count. Reject all edits if any non-programme group is uncertain.
    private static func classify(_ segments: inout [Segment], rules: VodHLSRules,
                                 thresholds: VodHLSAutomaticThresholds) -> VodHLSDisposition {
        struct Family: Equatable {
            let host: String
            let directory: String
            let fileType: String
            var adMarked: Bool {
                let markers: Set<Substring> = ["ad", "ads", "advert", "adverts", "advertisement", "advertisements"]
                return host.split(separator: ".").first.map({ markers.contains($0) }) == true
                    || directory.lowercased().split(separator: "/").last.map({ markers.contains($0) }) == true
            }
            init?(_ url: URL) {
                guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
                      let h = c.host, let separator = c.percentEncodedPath.lastIndex(of: "/") else { return nil }
                host = h.lowercased()
                directory = String(c.percentEncodedPath[..<separator])
                fileType = url.pathExtension.lowercased()
            }
        }
        guard let first = segments.first, let last = segments.last, first.disc != last.disc else { return .unchanged }
        guard rules.admits(first.url), let body = Family(first.url), !body.adMarked else { return .ambiguous }
        var start = 0, bodySeconds = 0.0, removedSeconds = 0.0, precedingBody = 0
        var cuts: [Range<Int>] = []
        while start < segments.count {
            var end = start + 1
            while end < segments.count, segments[end].disc == segments[start].disc { end += 1 }
            let block = start..<end
            guard let family = Family(segments[start].url),
                  segments[block].allSatisfy({ Family($0.url) == family }) else { return .ambiguous }
            let seconds = segments[block].reduce(0.0) { $0 + $1.duration }
            if family == body {
                guard segments[block].allSatisfy({ rules.admits($0.url) }) else { return .ambiguous }
                // Do not treat a one-segment interlude as an anchor between two cuts.
                guard cuts.last?.upperBound != start || block.count >= 2 else { return .ambiguous }
                precedingBody = block.count
                bodySeconds += seconds
            } else {
                guard precedingBody >= 2, end < segments.count, family.adMarked,
                      family.host != body.host || family.directory != body.directory,
                      segments[block].allSatisfy({ $0.url.query == nil }),
                      seconds <= thresholds.maximumGroupSeconds, cuts.count < 31 else { return .ambiguous }
                cuts.append(block)
                removedSeconds += seconds
                precedingBody = 0
            }
            start = end
        }
        guard !cuts.isEmpty else { return .unchanged }
        guard removedSeconds <= bodySeconds * thresholds.maximumRemovedFraction else { return .ambiguous }
        for block in cuts { for i in block { segments[i].excluded = true } }
        return .edited
    }

    /// The only accepted subset is a finite clear media playlist. Encryption, byte ranges, maps, master/alternate/LL
    /// renditions, time mappings and any extension we do not understand are returned untouched.
    /// Split kept runs rather than renumbering media after a midroll; no new segment need masquerade as an old sequence.
    public static func render(_ data: Data, finalURL: URL, rules: VodHLSRules) -> VodHLSRendition {
        func original(_ why: VodHLSDisposition) -> VodHLSRendition { .init(disposition: why, parts: [], skippedSegments: 0, sourceDuration: 0) }
        guard data.count <= maximumBytes, rules.admits(finalURL), let text = String(data: data, encoding: .utf8) else { return original(.unsupported) }
        guard !text.unicodeScalars.contains(where: { $0.value < 32 && $0 != "\n" && $0 != "\r" }) else { return original(.unsupported) }
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        guard lines.count <= 50_000, lines.first == "#EXTM3U", lines.allSatisfy({ $0.utf8.count <= 8192 && !$0.contains("\r") }) else { return original(.unsupported) }
        var seq: Int64 = 0, disc: Int64 = 0, headers: [String] = [], seen: Set<String> = []
        var rangeStart: Int?, declared: Double?, info: String?, duration = 0.0, ended = false, target: Int64?
        var segments: [Segment] = [], unconsumedDisc = false, rawDuration = 0.0
        func integer(_ s: String) -> Int64? {
            guard !s.isEmpty, s.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return Int64(s)
        }
        func decimal(_ s: String) -> Double? {
            guard !s.isEmpty, s.utf8.first != 46, s.utf8.last != 46,
                  s.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }),
                  let n = Double(s), n.isFinite, n > 0, n <= 86400 else { return nil }
            return n
        }
        for line in lines.dropFirst() where !line.isEmpty {
            guard !ended else { return original(.unsupported) }
            if !line.hasPrefix("#") {
                guard let tag = info, let target, duration.rounded() <= Double(target), !line.contains("\\"),
                      !line.unicodeScalars.contains(where: CharacterSet.whitespacesAndNewlines.contains),
                      let url = URL(string: line, relativeTo: finalURL)?.absoluteURL,
                      let parts = URLComponents(url: url, resolvingAgainstBaseURL: false), ["ts", "aac", "ac3", "mp3"].contains(url.pathExtension.lowercased()),
                      segments.count < 16_384 else { return original(.unsupported) }
                if !rules.admits(url) {
                    // Foreign segments may be examined as metadata only. They must all
                    // be removed below or the whole playlist is returned untouched.
                    guard rules.automaticThresholds != nil, parts.host?.isEmpty == false,
                          parts.host?.lowercased() != rules.origin.host?.lowercased(),
                          parts.scheme?.lowercased() == rules.origin.scheme?.lowercased(),
                          parts.user == nil, parts.password == nil, parts.fragment == nil,
                          parts.query == nil, parts.port == nil else { return original(.unsupported) }
                }
                // A path alone is not the identity of a query-selected segment. For these, only publisher cues are eligible.
                let exact = parts.query == nil && rules.matchesPath(parts.percentEncodedPath)
                segments.append(.init(start: rawDuration, url: url, info: tag, duration: duration, disc: disc, excluded: exact))
                rawDuration += duration; info = nil; unconsumedDisc = false; continue
            }
            let name = String(line.prefix(while: { $0 != ":" }))
            let value = line.dropFirst(name.count).dropFirst()
            // An intervening tag may change how EXTINF binds to its URI. Decline it, rather than guessing.
            guard info == nil else { return original(.unsupported) }
            switch name {
            case "#EXTINF":
                guard let comma = value.firstIndex(of: ","), let n = decimal(String(value[..<comma])) else { return original(.unsupported) }
                duration = n; info = line
            case "#EXT-X-VERSION", "#EXT-X-TARGETDURATION", "#EXT-X-PLAYLIST-TYPE", "#EXT-X-INDEPENDENT-SEGMENTS",
                 "#EXT-X-MEDIA-SEQUENCE", "#EXT-X-DISCONTINUITY-SEQUENCE":
                guard segments.isEmpty, !unconsumedDisc, seen.insert(name).inserted else { return original(.unsupported) }
                switch name {
                case "#EXT-X-VERSION":
                    guard let n = integer(String(value)), (1...10).contains(n) else { return original(.unsupported) }
                    headers.append(line)
                case "#EXT-X-TARGETDURATION":
                    guard let n = integer(String(value)), (1...86400).contains(n) else { return original(.unsupported) }
                    target = n; headers.append(line)
                case "#EXT-X-PLAYLIST-TYPE": guard value == "VOD" else { return original(.unsupported) }; headers.append(line)
                case "#EXT-X-INDEPENDENT-SEGMENTS": guard line == name else { return original(.unsupported) }; headers.append(line)
                case "#EXT-X-MEDIA-SEQUENCE":
                    guard let n = integer(String(value)), n <= Int64.max - 16_384 else { return original(.unsupported) }; seq = n
                default:
                    guard let n = integer(String(value)), n <= Int64.max - 50_000 else { return original(.unsupported) }; disc = n
                }
            case "#EXT-X-DISCONTINUITY":
                guard line == name, !unconsumedDisc else { return original(.unsupported) }
                disc += 1; unconsumedDisc = true
            case "#EXT-X-CUE-OUT":
                guard rules.automaticThresholds == nil else { return original(.ambiguous) }
                let v = String(value)
                guard rangeStart == nil, let n = decimal(v.hasPrefix("DURATION=") ? String(v.dropFirst(9)) : v) else { return original(.ambiguous) }
                rangeStart = segments.count; declared = n
            case "#EXT-X-CUE-IN":
                guard line == name, let start = rangeStart, let expected = declared, start < segments.count else { return original(.ambiguous) }
                let sum = segments[start...].reduce(0) { $0 + $1.duration }
                guard abs(sum - expected) < 0.05 else { return original(.ambiguous) }
                if rules.honorTimedCuePairs { for i in start..<segments.count { segments[i].excluded = true } }
                rangeStart = nil; declared = nil
            case "#EXT-X-ENDLIST":
                guard line == name, !unconsumedDisc else { return original(.unsupported) }; ended = true
            default:
                // Includes KEY/MAP/BYTERANGE, master/alternate tracks, GAP, date ranges, and unknown vendor cues/comments.
                return original(.unsupported)
            }
        }
        guard ended, info == nil, !segments.isEmpty, target != nil, segments.reduce(0, { $0 + $1.duration }) <= 604800 else { return original(.unsupported) }
        guard rangeStart == nil else { return original(.ambiguous) }
        if let thresholds = rules.automaticThresholds {
            let result = classify(&segments, rules: rules, thresholds: thresholds)
            guard result == .edited else { return original(result) }
            guard segments.allSatisfy({ $0.excluded || rules.admits($0.url) }) else { return original(.unsupported) }
        }
        let removed = segments.filter(\.excluded).count
        guard removed > 0 else { return original(.unchanged) }
        guard removed < segments.count else { return original(.noProgramme) }
        var parts: [VodHLSPart] = [], i = 0
        while i < segments.count {
            if segments[i].excluded { i += 1; continue }
            let start = i, first = seq + Int64(i)
            var currentDisc = segments[i].disc, length = 0.0
            var output = ["#EXTM3U"] + headers + ["#EXT-X-MEDIA-SEQUENCE:\(first)", "#EXT-X-DISCONTINUITY-SEQUENCE:\(currentDisc)"]
            while i < segments.count && !segments[i].excluded {
                let s = segments[i]
                if s.disc != currentDisc { output.append("#EXT-X-DISCONTINUITY"); currentDisc = s.disc }
                output.append(s.info); output.append(s.url.absoluteString); length += s.duration; i += 1
            }
            // Starting a new run in a dependency chain could drop a reference frame. Require independently decodable
            // media on a cut boundary unless the packager already declared a timestamp/encoding discontinuity there.
            if start > 0, segments[start].disc == segments[start-1].disc, !seen.contains("#EXT-X-INDEPENDENT-SEGMENTS") { return original(.ambiguous) }
            // Require a strictly resolvable binary64 gap across every removed ad break so kept parts never overlap.
            if let prev = parts.last, prev.sourceStart + prev.duration >= segments[start].start { return original(.ambiguous) }
            output.append("#EXT-X-ENDLIST"); output.append("")
            parts.append(.init(playlist: Data(output.joined(separator: "\n").utf8), duration: length, sourceStart: segments[start].start, firstSequence: first))
            if parts.count > 32 { return original(.unsupported) }
        }
        return .init(disposition: .edited, parts: parts, skippedSegments: removed, sourceDuration: rawDuration)
    }
}
