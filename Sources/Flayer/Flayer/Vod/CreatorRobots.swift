import Foundation

/// Bounded RFC 9309 subset. Unsupported access extensions are refused rather than ignored;
/// literal matching is byte-oriented, case-sensitive for paths, combines matching groups.
struct CreatorRobots {
    private struct Group { var agents: [String] = [], rules: [(allow:Bool, pattern:[UInt8], specificity:Int)] = []; var stop = false }
    private var rules: [(allow:Bool,pattern:[UInt8],specificity:Int)] = [], stop = false
    init(_ data: Data) throws {
        guard data.count <= 512*1024, let text = String(data:data,encoding:.utf8) else { throw CreatorFeedError.robotsDenied }
        var groups: [Group] = [], g = Group(), hasRule = false, lines = 0
        let contents = text.first == "\u{feff}" ? text.dropFirst() : text[...]
        for raw in contents.split(whereSeparator:\.isNewline) {
            lines += 1; guard lines <= 16_384, raw.utf8.count <= 2048 else { throw CreatorFeedError.robotsDenied }
            let line = raw.prefix(while:{ $0 != "#" }).trimmingCharacters(in:.whitespacesAndNewlines)
            if line.isEmpty { continue }
            guard let j = line.firstIndex(of:":") else { throw CreatorFeedError.robotsDenied }
            let key = line[..<j].trimmingCharacters(in:.whitespaces).lowercased()
            let value = line[line.index(after:j)...].trimmingCharacters(in:.whitespaces)
            if key == "user-agent" {
                if hasRule { groups.append(g); g = Group(); hasRule = false }
                guard !value.isEmpty, value.utf8.count <= 128 else { throw CreatorFeedError.robotsDenied }
                g.agents.append(value.lowercased())
            } else if !g.agents.isEmpty {
                if key == "sitemap" { continue }
                hasRule = true
                if key != "allow" && key != "disallow" { g.stop = true; continue }
                if value.isEmpty { continue }
                guard value.first == "/", value.utf8.count <= 1024, value.filter({ $0 == "*" }).count <= 32 else { g.stop = true; continue }
                guard let pattern = Self.normalized(value) else { throw CreatorFeedError.robotsDenied }
                g.rules.append((key == "allow",pattern,pattern.filter({ $0 != 42 && $0 != 36 }).count))
            }
        }
        if !g.agents.isEmpty { groups.append(g) }
        guard groups.count <= 512 else { throw CreatorFeedError.robotsDenied }
        var chosen = groups.filter { $0.agents.contains("flayerfeed") }
        if chosen.isEmpty { chosen = groups.filter { $0.agents.contains("*") } }
        rules = chosen.flatMap(\.rules); stop = chosen.contains(where:\.stop)
        guard rules.count <= 1024 else { throw CreatorFeedError.robotsDenied }
    }
    private static func normalized(_ str: String) -> [UInt8]? {
        let b = Array(str.utf8), hex = Array("0123456789ABCDEF".utf8)
        func digit(_ c: UInt8) -> Int? { switch c { case 48...57:return Int(c-48); case 65...70:return Int(c-55); case 97...102:return Int(c-87); default:return nil } }
        func unreserved(_ c: UInt8)->Bool { (65...90).contains(c) || (97...122).contains(c) || (48...57).contains(c) || [45,46,95,126].contains(c) }
        var out: [UInt8] = [], i = 0
        while i < b.count {
            let c = b[i]
            if c == 37 {
                guard i+2 < b.count, let a = digit(b[i+1]), let d = digit(b[i+2]) else { return nil }
                let v = UInt8(a*16+d)
                if unreserved(v) { out.append(v) } else { out += [37,hex[a],hex[d]] }; i += 3
            } else if c >= 128 { out += [37,hex[Int(c)/16],hex[Int(c)%16]]; i += 1 }
            else { guard c >= 32 && c != 127 else { return nil }; out.append(c); i += 1 }
        }
        return out
    }
    func permits(_ u: URL) -> Bool {
        guard !stop, let c = URLComponents(url:u,resolvingAgainstBaseURL:false),
              let path = Self.normalized((c.percentEncodedPath.isEmpty ? "/" : c.percentEncodedPath) + (c.percentEncodedQuery.map { "?" + $0 } ?? "")) else { return false }
        var rank = -1, allowed = true, budget = 2_000_000
        for rule in rules where rule.specificity >= rank {
            let p = rule.pattern, anchored = p.last == 36, n = p.count - (anchored ? 1 : 0)
            var i = 0, j = 0, star = -1, restart = 0
            var match = false
            while true {
                budget -= 1; if budget < 0 { return false }
                if i == n && (!anchored || j == path.count) { match = true; break }
                if i < n && p[i] == 42 { star = i; restart = j; i += 1; continue }
                if i < n && j < path.count && p[i] == path[j] { i += 1; j += 1; continue }
                if star >= 0 && restart < path.count { restart += 1; j = restart; i = star + 1; continue }
                break
            }
            if match { allowed = rule.specificity == rank ? (allowed || rule.allow) : rule.allow; rank = rule.specificity }
        }
        return allowed
    }
}
