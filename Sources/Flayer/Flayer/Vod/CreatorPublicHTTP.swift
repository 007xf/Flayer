import Foundation
import CVodPublicHTTP

protocol CreatorPublicFetching: Sendable {
    func get(_ url: URL, cap: Int) async throws -> CreatorFeedHTTPReply
}
enum CreatorPublicURL {
    static func sameOrigin(_ a: URL, _ b: URL) -> Bool {
        func port(_ u: URL) -> Int { u.port ?? (u.scheme?.lowercased() == "https" ? 443 : 80) }
        return a.scheme?.lowercased() == b.scheme?.lowercased() && a.host?.lowercased() == b.host?.lowercased() && port(a) == port(b)
    }
    // Only explicit publisher authorization grants these additional requests. Query-based standard
    // feeds may use harmless enumerated selector values; no arbitrary keys, queries, fragments or userinfo.
    static func clean(_ raw: String, base: URL? = nil, origin: URL? = nil) -> URL? {
        guard let u = CreatorFeedInput.url(raw,base:base), u.absoluteString.utf8.count <= 4096,
              u.scheme?.lowercased() == "https", let c = URLComponents(url:u,resolvingAgainstBaseURL:false),
              c.fragment == nil, !MediaPersistence.hasCredentialEvidence(u),
              (try? LiveURLPolicy.validatedURL(u.absoluteString)) != nil,
              origin.map({ sameOrigin($0,u) }) ?? true else { return nil }
        if let query = c.queryItems {
            guard query.count == 1, ["feed","format","output"].contains(query[0].name),
                  ["rss","rss2","atom","json","jsonfeed","xml"].contains(query[0].value ?? "") else { return nil }
        }
        // Narrow public paths, avoid differential path interpretation between HTTP servers and robots.txt.
        let rawPath = c.percentEncodedPath.lowercased()
        guard !["%2f","%5c","%25","%3f","%23","%2e",";","//"].contains(where:rawPath.contains),
              !c.path.split(separator:"/").contains(where: { $0 == "." || $0 == ".." }) else { return nil }
        return u
    }
    static func mime(_ value: String?) -> String {
        value?.lowercased().split(separator:";").first.map { $0.trimmingCharacters(in:.whitespacesAndNewlines) } ?? ""
    }
    static func forbids(_ directives: String?) -> Bool {
        guard let raw = directives, !raw.isEmpty else { return false }
        guard raw.utf8.count <= 1024 else { return true }
        // Honor any agent-qualified restriction as well. Unknown or conflicting directives fail closed.
        return !raw.lowercased().split(whereSeparator:{ $0 == "," || $0 == ":" || $0.isWhitespace }).allSatisfy {
            ["all","index","follow","archive","flayerfeed","robots"].contains($0)
        }
    }
}

struct CreatorPublicHTTP: CreatorPublicFetching {
    private var fixture: URL?
    init() {}
    #if DEBUG
    init(loopbackFixture u: URL) {
        precondition(u.host == "127.0.0.1" && u.scheme == "http" && u.port != nil); fixture = u
    }
    #endif
    private final class Stop: @unchecked Sendable {
        private let lock = NSLock(); private var cancelled = false
        func cancel() { lock.withLock { cancelled = true } }
        var set: Bool { lock.withLock { cancelled } }
    }
    func get(_ url: URL, cap: Int) async throws -> CreatorFeedHTTPReply {
        let own = fixture.map { CreatorPublicURL.sameOrigin($0,url) } ?? false
        guard (CreatorPublicURL.clean(url.absoluteString) != nil || (own && url.query == nil && url.fragment == nil && url.user == nil && url.password == nil)),
              cap > 0, cap <= CreatorFeedInput.maxBody else { throw CreatorFeedError.authorizationRequired }
        let stop = Stop(), port: UInt16 = own ? UInt16(exactly:url.port ?? 0) ?? 0 : 0
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { cont in
                DispatchQueue.global(qos:.utility).async {
                    var body: UnsafeMutablePointer<UInt8>?, n = 0, status = 0, info = fv_public_metadata()
                    let result = fv_public_get_meta(url.absoluteString,"FlayerFeed/1.0",6000,cap,port,
                        { p in p.map { Unmanaged<Stop>.fromOpaque($0).takeUnretainedValue().set ? 1 : 0 } ?? 1 },
                        Unmanaged.passUnretained(stop).toOpaque(),&body,&n,&status,&info)
                    defer { fv_body_free(body) }
                    if stop.set || result == 5 { cont.resume(throwing:CancellationError()); return }
                    guard result == 0 else {
                        let e: CreatorFeedError = switch result {
                        case 2: .timeout; case 3: .tooLarge; case 4: .accessDenied; case 6: .tls; case 7: .offline; default: .network
                        }; cont.resume(throwing:e); return
                    }
                    func field<T>(_ v: inout T) -> String? {
                        withUnsafeBytes(of:&v) { b in let s = b.prefix(while:{ $0 != 0 }); return s.isEmpty ? nil : String(decoding:s,as:UTF8.self) }
                    }
                    cont.resume(returning:.init(status:status,data:body.map { Data(bytes:$0,count:n) } ?? Data(),finalURL:url,
                        mime:field(&info.mime),retryAfter:field(&info.retry),robots:field(&info.robots),authRequired:info.auth_required != 0))
                }
            }
        } onCancel: { stop.cancel() }
    }
}
