import Foundation
import CVodPublicHTTP
import FlayerDomainRules

public enum VodSupplyError: String, Error, Sendable, Codable {
    case disabled, invalidConfig, invalidAddress, tooLarge, invalidOptions, unknownSource, unknownFeed, duplicateFeed, busy, stale, tooManySources, cooldown, storage
}
public enum VodImportSkip: String, Codable, Sendable {
    case malformed, scriptOrPlugin, xmlNotSupported, unsupportedProtocol, notDirectCMS, unsafeEndpoint, searchDisabled, duplicate, limit
}
public struct VodSkippedSite: Equatable, Sendable {
    /// Zero-based original position.
    public let index: Int
    public let reason: VodImportSkip
    /// A short, plain configuration label only. Never synthesize a label from the endpoint.
    public let displayName: String?

    init(index: Int, reason: VodImportSkip) {
        self.init(index: index, reason: reason, displayName: nil)
    }

    fileprivate init(index: Int, reason: VodImportSkip, displayName: String?) {
        self.index = index
        self.reason = reason
        self.displayName = displayName.flatMap { raw in
            guard raw.utf8.count <= 256 else { return nil }
            let name = raw.trimmingCharacters(in: .whitespaces)
            // A rejected entry can contain scripts, signed URLs, headers or control characters.
            let allowed = CharacterSet.alphanumerics.union(.nonBaseCharacters)
                .union(CharacterSet(charactersIn: " -_()[]+（）【】·")) // l10n-ignore: Label punctuation whitelist.
            let folded = name.lowercased()
            let rejected = ["bearer ", "authorization ", "cookie ", "token ", "csp_"]
            guard name.unicodeScalars.contains(where: CharacterSet.alphanumerics.contains),
                  name.unicodeScalars.allSatisfy(allowed.contains),
                  !rejected.contains(where: { folded.hasPrefix($0) })
            else { return nil }
            return name
        }
    }
}
public struct VodImportReport: Equatable, Sendable {
    public var accepted: [VodSource]
    public var skipped: [VodSkippedSite]
    public internal(set) var added = 0
}
public struct VodSourceCategory: Equatable, Sendable {
    public let id: Int
    public let parentID: Int?
    public let name: String
}
public struct VodBrowseFilter: Equatable, Sendable {
    public var categoryID: Int?
    public var year: Int?
    /// Exact comma/Chinese-comma/slash/pipe-delimited genre tag or category title; not a title keyword.
    public var genre: String?
    public init(categoryID: Int? = nil, year: Int? = nil, genre: String? = nil) {
        self.categoryID = categoryID; self.year = year; self.genre = genre
    }
}
public enum VodContentClassification {
    static func simplified(_ s: String) -> String {
        guard !s.utf8.allSatisfy({ $0 < 128 }) else { return s }
        return s.applyingTransform(StringTransform("Hant-Hans"), reverse: false) ?? s
    }
    static func variants(_ text: String, enabled: Bool) -> [String] {
        guard enabled, text.unicodeScalars.contains(where: { (0x3400...0x9fff).contains($0.value) || $0.value >= 0x20000 && $0.value <= 0x3134f }) else { return [text] }
        var seen = Set<String>()
        return [text, simplified(text), text.applyingTransform(StringTransform("Hans-Hant"), reverse: false) ?? text]
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }
    static func tags(_ text: String?) -> [String] {
        guard let text else { return [] }
        return simplified(String(text.prefix(2048))).lowercased().components(separatedBy: CharacterSet(charactersIn: ",，、/|;；"))  // l10n-ignore: Source metadata separators; translating them changes parsing.
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }
    static func adultLabel(_ text: String?) -> Bool {
        tags(text).contains { label in
            ["成人","伦理","成人区","成人内容","限制级"].contains(label) ||  // l10n-ignore: Match category tags supplied by feeds, not interface labels.
                ["伦理片","成人电影","成人视频","色情","情色","三级片","里番","写真福利","无码","有码"].contains(where: { label.contains($0) }) ||  // l10n-ignore: Match vendor category aliases verbatim.
                label.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains(where: { ["adult","porn","xxx","nsfw"].contains($0) }) ||
                label == "18+" || label == "r18" || label == "r-18"
        }
    }
}

struct VodPublicMetadataTransport: Sendable {
    // Only the test initializer may authorize one numeric loopback origin. Release builds have no switch.
    private var fixtureOrigin: URL?
    init() {}
    #if DEBUG
    init(loopbackFixture origin: URL) {
        precondition(origin.host == "127.0.0.1" && origin.scheme == "http" && origin.port != nil)
        fixtureOrigin = origin
    }
    #endif
    private func isFixture(_ u: URL) -> Bool {
        guard let f = fixtureOrigin else { return false }
        return u.scheme == f.scheme && u.host == f.host && u.port == f.port
    }
    func permitted(_ u: URL) -> Bool {
        guard u.absoluteString.utf8.count <= 4096, u.user == nil, u.password == nil, u.fragment == nil,
              let scheme = u.scheme?.lowercased(), ["http","https"].contains(scheme),
              !(u.absoluteString.removingPercentEncoding ?? u.absoluteString).contains("\\"),
              !(u.absoluteString.removingPercentEncoding ?? u.absoluteString).unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !MediaPersistence.hasCredentialEvidence(u) else { return false }
        return isFixture(u) || (try? LiveURLPolicy.validatedURL(u.absoluteString)) != nil
    }
    func feedURL(_ s: String) throws -> URL {
        guard let c = URLComponents(string: s.trimmingCharacters(in: .whitespacesAndNewlines)), let u = c.url, permitted(u),
              (c.queryItems ?? []).allSatisfy({ ["v","version","lang","format","branch"].contains($0.name.lowercased()) && ($0.value?.utf8.count ?? 0) <= 80 })
        else { throw VodSupplyError.invalidAddress }
        return u
    }
    private final class Cancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        func stop() { lock.lock(); cancelled = true; lock.unlock() }
        func read() -> Int32 { lock.lock(); defer { lock.unlock() }; return cancelled ? 1 : 0 }
    }
    func get(_ u: URL, timeout: TimeInterval, cap: Int, userAgent: String = VodCMSClient.defaultUserAgent) async throws -> Data {
        guard permitted(u), timeout.isFinite, cap > 0 && cap <= 16*1024*1024,
              userAgent.utf8.count <= 1024 && !userAgent.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw VodClientError.unsupportedEndpoint }
        let token = Cancellation()
        let fixture: UInt16 = isFixture(u) ? UInt16(exactly: u.port ?? 0) ?? 0 : 0
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    var bytes: UnsafeMutablePointer<UInt8>?, n = 0, status = 0
                    let result = fv_public_get(u.absoluteString, userAgent, Int(min(600, max(0.1, timeout))*1000), cap,
                                               fixture, { p in
                        p.map { Unmanaged<Cancellation>.fromOpaque($0).takeUnretainedValue().read() } ?? 1
                    }, Unmanaged.passUnretained(token).toOpaque(), &bytes, &n, &status)
                    defer { fv_body_free(bytes) }
                    if token.read() != 0 || result == 5 { continuation.resume(throwing: CancellationError()); return }
                    let failure: VodClientError?
                    switch result {
                    case 0:
                        if (200...299).contains(status) { failure = nil }
                        else if (300...399).contains(status) { failure = .redirectRefused }
                        else if status == 404 || status == 405 { failure = .unsupportedEndpoint }
                        else { failure = .httpStatus(status) }
                    case 2: failure = .timeout
                    case 3: failure = .tooLarge
                    case 4: failure = .unsupportedEndpoint
                    default: failure = .unreachable
                    }
                    if let failure { continuation.resume(throwing: failure) }
                    else { continuation.resume(returning: bytes.map { Data(bytes: $0, count: n) } ?? Data()) }
                }
            }
        } onCancel: { token.stop() }
    }
}

enum VodTVBoxImport {
    static let byteLimit = VodExportRules.byteLimit, siteLimit = VodExportRules.siteLimit
    static func parse(_ data: Data, base: URL? = nil, transport: VodPublicMetadataTransport = .init()) throws -> VodImportReport {
        do { try VodExportRules.validateSerializedByteCount(data.count) } catch { throw VodSupplyError.tooLarge }
        guard let obj = try? JSONSerialization.jsonObject(with: normalizedJSON(data)) else { throw VodSupplyError.invalidConfig }
        let sites = try sourceRows(obj)
        do { try VodExportRules.validateSiteCount(sites.count) } catch { throw VodSupplyError.tooManySources }
        var report = VodImportReport(accepted: [], skipped: [])
        var seen = Set<String>()
        for (index,raw) in sites.enumerated() {
            func skip(_ why: VodImportSkip) {
                let name = (raw as? [String:Any])?["name"] as? String
                report.skipped.append(.init(index: index, reason: why, displayName: name))
            }
            guard let row = raw as? [String:Any], let rawAPI = row["api"] as? String, !rawAPI.isEmpty,
                  rawAPI.utf8.count <= 4096, let kind = (row["type"] == nil ? 1 : scalarInt(row["type"])) else { skip(.malformed); continue }
            if [2,3].contains(kind) || row["jar"] != nil || rawAPI.lowercased().hasPrefix("csp_") ||
                [".js",".jar",".py",".mjs"].contains(where: { rawAPI.lowercased().components(separatedBy: "?")[0].hasSuffix($0) }) {
                skip(.scriptOrPlugin); continue
            }
            if kind == 0 { skip(.xmlNotSupported); continue }
            guard kind == 1 else { skip(.unsupportedProtocol); continue }
            let flags = [row["searchable"], row["search"]].compactMap { $0 }
            guard !flags.contains(where: { scalarInt($0) == 0 || ($0 as? Bool) == false }) else { skip(.searchDisabled); continue }
            guard (row["header"] == nil || (row["header"] as? [String:Any])?.isEmpty == true),
                  (row["headers"] == nil || (row["headers"] as? [String:Any])?.isEmpty == true),
                  row["type"] != nil || row["playUrl"] == nil || (row["playUrl"] as? String) == "",
                  row["ext"] == nil || (row["ext"] as? String) == "" else { skip(.notDirectCMS); continue }
            guard !rawAPI.hasPrefix("//"), !rawAPI.contains("\\"),
                  let u = URL(string: rawAPI, relativeTo: base)?.absoluteURL, transport.permitted(u),
                  let c = URLComponents(url: u, resolvingAgainstBaseURL: false) else { skip(.unsafeEndpoint); continue }
            if u.path.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/")).hasSuffix("/at/xml") {
                skip(.xmlNotSupported); continue
            }
            guard let exact = VodSource.directEndpoint(c) else { skip(.notDirectCMS); continue }
            var root = c; root.query = nil
            guard let rootURL = root.url, let normalized = try? VodSource.validatedBaseURL(rootURL.absoluteString)
            else { skip(.unsafeEndpoint); continue }
            var source = VodSource(name: (row["name"] as? String) ?? "", baseURL: normalized)
            source.origin = .importedConfig
            source.publicNetworkOnly = true
            if exact != source.apiEndpointURL { source.importedEndpoint = exact }
            source.enabled = (row["flayerEnabled"] as? Bool) ?? (row["isActive"] as? Bool) ?? true
            let tags = (row["categories"] as? [String]) ?? VodContentClassification.tags(row["categories"] as? String)
            // Mixed-category providers are filtered item-by-item; never hide a mixed source just for having one flagged category.
            source.adult = (row["adult"] as? Bool) == true || (row["adult"] as? String) == "1" ||
                VodContentClassification.adultLabel(source.name) || (!tags.isEmpty && tags.allSatisfy(VodContentClassification.adultLabel))
            guard seen.insert(VodSource.addressKey(source.baseURL)).inserted else { skip(.duplicate); continue }
            report.accepted.append(source)
        }
        return report
    }
    /// Accept only data containers we know; never follow extra config links or evaluate script values.
    private static func sourceRows(_ object: Any) throws -> [Any] {
        if let rows = object as? [Any] {
            guard !rows.isEmpty else { throw VodSupplyError.invalidConfig }
            return rows
        }
        guard let root = object as? [String:Any] else { throw VodSupplyError.invalidConfig }
        for key in ["sites", "site", "api_site", "apiSites", "sources"] {
            guard let value = root[key] else { continue }
            if let rows = value as? [Any] { return rows }
            guard ["api_site", "apiSites", "sources"].contains(key),
                  let entries = value as? [String:Any] else { throw VodSupplyError.invalidConfig }
            guard entries.count <= siteLimit else { throw VodSupplyError.tooManySources }
            return entries.keys.sorted().map { key -> Any in
                var entry: [String:Any]
                if let row = entries[key] as? [String:Any] { entry = row }
                else if let api = entries[key] as? String { entry = ["api": api] }
                else { return NSNull() }
                if entry["name"] == nil {
                    entry["name"] = VodSkippedSite(index: 0, reason: .malformed, displayName: key).displayName
                }
                return entry
            }
        }
        throw VodSupplyError.invalidConfig
    }

    /// Linear-time UTF-8 JSON cleanup. Replace comments with whitespace (never join adjacent
    /// tokens); recognize a trailing comma only after a value. Foundation still parses the JSON.
    private static func normalizedJSON(_ data: Data) throws -> Data {
        guard String(data: data, encoding: .utf8) != nil else { throw VodSupplyError.invalidConfig }
        let bytes = Array(data)
        var i = bytes.starts(with: [0xef, 0xbb, 0xbf]) ? 3 : 0
        var output: [UInt8] = []; output.reserveCapacity(bytes.count)
        var quoted = false, escaped = false, depth = 0, last: UInt8?, comma: Int?
        while i < bytes.count {
            let c = bytes[i]; i += 1
            if quoted {
                output.append(c)
                if escaped { escaped = false }
                else if c == 92 { escaped = true }
                else if c == 34 { quoted = false }
                continue
            }
            if c == 47, i < bytes.count {
                if bytes[i] == 47 {
                    i += 1
                    while i < bytes.count, bytes[i] != 10 && bytes[i] != 13 { i += 1 }
                    output.append(32); continue
                }
                if bytes[i] == 42 {
                    i += 1
                    while i + 1 < bytes.count, bytes[i] != 42 || bytes[i + 1] != 47 { i += 1 }
                    guard i + 1 < bytes.count else { throw VodSupplyError.invalidConfig }
                    i += 2; output.append(32); continue
                }
            }
            if [9, 10, 13, 32].contains(c) { output.append(c); continue }
            if c == 44 {
                guard last != nil && last != 44 && last != 91 && last != 123 && last != 58 else {
                    throw VodSupplyError.invalidConfig
                }
                comma = output.count
            } else {
                if c == 93 || c == 125 {
                    guard depth > 0 else { throw VodSupplyError.invalidConfig }
                    depth -= 1
                    if let comma { output[comma] = 32 }
                } else if c == 91 || c == 123 {
                    depth += 1
                    guard depth <= 64 else { throw VodSupplyError.invalidConfig }
                } else if c == 34 { quoted = true }
                comma = nil
            }
            output.append(c); last = c
        }
        guard !quoted && depth == 0 else { throw VodSupplyError.invalidConfig }
        return Data(output)
    }

    private static func scalarInt(_ value: Any?) -> Int? {
        if let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
           n.doubleValue.isFinite, n.doubleValue.rounded() == n.doubleValue { return Int(exactly: n.doubleValue) }
        return (value as? String).flatMap(Int.init)
    }
    static func export(_ sources: [VodSource]) throws -> Data {
        let cleaned = VodSource.sanitized(sources)
        do { try VodExportRules.validateSiteCount(cleaned.count) } catch { throw VodSupplyError.tooManySources }
        let sites: [[String:Any]] = cleaned.map { s in
            ["key":s.id.uuidString,"name":s.name,"type":1,"api":(s.importedEndpoint ?? s.apiEndpointURL).absoluteString,
             "searchable":1,"flayerEnabled":s.enabled,"adult":s.adult]
        }
        let data = try JSONSerialization.data(withJSONObject: ["sites":sites], options: [.prettyPrinted,.sortedKeys,.withoutEscapingSlashes])
        do { try VodExportRules.validateSerializedByteCount(data.count) } catch { throw VodSupplyError.tooLarge }
        return data
    }
}
