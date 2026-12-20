import Foundation
import CVodPublicHTTP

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
    static let byteLimit = 1024*1024, siteLimit = 256
    static func parse(_ data: Data, base: URL? = nil, transport: VodPublicMetadataTransport = .init()) throws -> VodImportReport {
        guard data.count <= byteLimit else { throw VodSupplyError.tooLarge }
        guard let obj = try? JSONSerialization.jsonObject(with: data), let root = obj as? [String:Any],
              let sites = (root["sites"] ?? root["site"]) as? [Any] else { throw VodSupplyError.invalidConfig }
        guard sites.count <= siteLimit else { throw VodSupplyError.tooManySources }
        var report = VodImportReport(accepted: [], skipped: [])
        var seen = Set<String>()
        for (index,raw) in sites.enumerated() {
            func skip(_ why: VodImportSkip) {
                let name = (raw as? [String:Any])?["name"] as? String
                report.skipped.append(.init(index: index, reason: why, displayName: name))
            }
            guard let row = raw as? [String:Any], let rawAPI = row["api"] as? String, !rawAPI.isEmpty,
                  rawAPI.utf8.count <= 4096, let kind = scalarInt(row["type"]) else { skip(.malformed); continue }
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
                  row["playUrl"] == nil || (row["playUrl"] as? String) == "",
                  row["ext"] == nil || (row["ext"] as? String) == "" else { skip(.notDirectCMS); continue }
            guard !rawAPI.hasPrefix("//"), !rawAPI.contains("\\"),
                  let u = URL(string: rawAPI, relativeTo: base)?.absoluteURL, transport.permitted(u),
                  let c = URLComponents(url: u, resolvingAgainstBaseURL: false) else { skip(.unsafeEndpoint); continue }
            let path = u.path.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let suffix = VodSource.apiPath.dropFirst()
            let direct = [String(suffix), String(suffix) + "/at/json"].contains { path == $0 || path.hasSuffix("/" + $0) }
            if path.hasSuffix("/at/xml") { skip(.xmlNotSupported); continue }
            // The TVBox type is declarative; do not guess/execute arbitrary endpoints. Known JSON API
            // paths may be nonstandard (e.g. /inc/apijson.php); the MacCMS envelope is still checked for every call.
            let custom = ["api","apijson","jsonapi","api.json","apijson.php","jsonapi.php","api.php"].contains(u.lastPathComponent.lowercased())
            guard direct || custom, (c.queryItems ?? []).allSatisfy({ $0.name == "at" && $0.value == "json" })
            else { skip(.notDirectCMS); continue }
            var root = c; root.query = nil
            guard let rootURL = root.url, var source = try? VodSource(name: (row["name"] as? String) ?? "", address: rootURL.absoluteString)
            else { skip(.unsafeEndpoint); continue }
            source.origin = .importedConfig
            source.publicNetworkOnly = true; source.importedEndpoint = u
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
    private static func scalarInt(_ value: Any?) -> Int? {
        if let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
           n.doubleValue.isFinite, n.doubleValue.rounded() == n.doubleValue { return Int(exactly: n.doubleValue) }
        return (value as? String).flatMap(Int.init)
    }
    static func export(_ sources: [VodSource]) throws -> Data {
        let cleaned = VodSource.sanitized(sources)
        guard cleaned.count <= siteLimit else { throw VodSupplyError.tooManySources }
        let sites: [[String:Any]] = cleaned.map { s in
            ["key":s.id.uuidString,"name":s.name,"type":1,"api":s.apiEndpointURL.absoluteString,
             "searchable":1,"flayerEnabled":s.enabled,"adult":s.adult]
        }
        let data = try JSONSerialization.data(withJSONObject: ["sites":sites], options: [.prettyPrinted,.sortedKeys,.withoutEscapingSlashes])
        guard data.count <= byteLimit else { throw VodSupplyError.tooLarge }
        return data
    }
}
