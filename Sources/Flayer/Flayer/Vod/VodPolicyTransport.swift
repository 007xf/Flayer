import CVodPublicHTTP
import Foundation

struct VodPinnedRequest: Sendable {
  enum Kind: Int32, Sendable {
    case proxy = 1
    case resolver = 2
    case origin = 3
  }
  let kind: Kind, url: URL, userAgent: String, proxy: URL?, peerHost: String, peerIP: String,
    port: UInt16, body: Data?
  let timeout: TimeInterval, cap: Int
}
struct VodPolicyTransport: Sendable {
  typealias Loader = @Sendable (VodPinnedRequest) async throws -> Data
  var load: Loader = { try await VodPolicyTransport.perform($0) }

  private static func peer(_ u: URL) throws -> (String, UInt16) {
    guard let c = URLComponents(url: u, resolvingAgainstBaseURL: false),
      VodRouteAddress.strictAuthority(u.absoluteString, c),
      let h = c.host.flatMap(VodRouteAddress.host),
      let s = c.scheme?.lowercased(), ["http", "https"].contains(s),
      c.user == nil, c.password == nil, c.fragment == nil,
      let port = UInt16(exactly: c.port ?? (s == "https" ? 443 : 80)), port != 0
    else { throw VodNetworkPolicyError.invalidTarget }
    return (h, port)
  }
  static func publicDomain(_ h: String) -> Bool {
    guard h.contains("."), VodRouteAddress.ip(h) == nil else { return false }
    return ![
      "localhost", "local", "localdomain", "lan", "internal", "intranet", "home", "test", "invalid",
      "example", "onion", "alt", "home.arpa", "in-addr.arpa", "ip6.arpa",
    ].contains { h == $0 || h.hasSuffix("." + $0) }
  }
  func get(
    source: VodSource, url: URL, policy p: VodSourceNetworkPolicy, userAgent: String,
    timeout: TimeInterval, cap: Int, authorized: @escaping @Sendable () async throws -> Void = {}
  ) async throws -> Data {
    guard !source.publicNetworkOnly else { throw VodNetworkPolicyError.importedRouteNotAllowed }
    let target = try Self.peer(url)
    let origin = try Self.peer(source.apiEndpointURL)
    guard target == origin, url.scheme?.lowercased() == source.apiEndpointURL.scheme?.lowercased(),
      url.path == source.apiEndpointURL.path, timeout.isFinite, cap > 0, cap <= 16 * 1024 * 1024
    else { throw VodNetworkPolicyError.invalidTarget }
    let end = ProcessInfo.processInfo.systemUptime + min(600, max(0.1, timeout))
    func remaining() throws -> TimeInterval {
      try Task.checkCancellation()
      let t = end - ProcessInfo.processInfo.systemUptime
      guard t >= 0.001 else { throw VodNetworkPolicyError.timeout }
      return t
    }
    if let proxy = p.proxy {
      let (host, port) = try Self.peer(proxy)
      guard let ip = VodRouteAddress.ip(host) else { throw VodNetworkPolicyError.invalidProxy }
      try await authorized()
      return try await load(
        .init(
          kind: .proxy, url: url, userAgent: userAgent, proxy: proxy, peerHost: host, peerIP: ip,
          port: port, body: nil, timeout: remaining(), cap: cap))
    }
    guard let resolver = p.resolver, let bootstrap = p.resolverBootstrapIP else {
      throw VodNetworkPolicyError.unsupportedRoute
    }
    let ip: String
    if let literal = VodRouteAddress.ip(target.0) {
      ip = literal
    }  // Exact operator-entered address; no DNS needed.
    else {
      guard Self.publicDomain(target.0) else { throw VodNetworkPolicyError.invalidTarget }
      let (host, port) = try Self.peer(resolver)
      var candidate: String?
      for type: UInt16 in [1, 28] {
        let body = try VodDNSMessage.query(target.0, type: type)
        try await authorized()
        let answer = try await load(
          .init(
            kind: .resolver, url: resolver, userAgent: "Flayer-DNS/1", proxy: nil, peerHost: host,
            peerIP: bootstrap, port: port, body: body, timeout: remaining(), cap: 65535))
        let addresses = try VodDNSMessage.addresses(answer, host: target.0, type: type)
        guard addresses.allSatisfy({ fv_policy_public_ip($0) != 0 }) else {
          throw VodNetworkPolicyError.blockedAddress
        }
        if let found = addresses.first {
          candidate = found
          break
        }
      }
      guard let candidate else { throw VodNetworkPolicyError.resolveFailed }
      ip = candidate
    }
    try await authorized()
    return try await load(
      .init(
        kind: .origin, url: url, userAgent: userAgent, proxy: nil, peerHost: target.0, peerIP: ip,
        port: target.1, body: nil, timeout: remaining(), cap: cap))
  }
  private final class Cancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    func stop() {
      lock.lock()
      cancelled = true
      lock.unlock()
    }
    func read() -> Int32 {
      lock.lock()
      defer { lock.unlock() }
      return cancelled ? 1 : 0
    }
  }
  static func perform(_ r: VodPinnedRequest) async throws -> Data {
    let token = Cancellation()
    return try await withTaskCancellationHandler {
      try Task.checkCancellation()
      return try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .utility).async {
          var bytes: UnsafeMutablePointer<UInt8>?
          var n = 0
          var status = 0
          let result: Int32 = (r.body ?? Data()).withUnsafeBytes { body in
            fv_policy_fetch(
              r.kind.rawValue, r.url.absoluteString, r.userAgent, r.proxy?.absoluteString ?? "",
              r.peerHost, r.peerIP, r.port,
              body.bindMemory(to: UInt8.self).baseAddress, body.count,
              Int(max(1, min(600, r.timeout) * 1000)), r.cap,
              { p in
                p.map { Unmanaged<Cancellation>.fromOpaque($0).takeUnretainedValue().read() } ?? 1
              },
              Unmanaged.passUnretained(token).toOpaque(), &bytes, &n, &status)
          }
          defer { fv_body_free(bytes) }
          if token.read() != 0 || result == 5 {
            continuation.resume(throwing: CancellationError())
            return
          }
          let error: Error?
          switch result {
          case 0 where (200...299).contains(status): error = nil
          case 0 where (300...399).contains(status): error = VodNetworkPolicyError.refusedRedirect
          case 0: error = VodClientError.httpStatus(status)
          case 2: error = VodNetworkPolicyError.timeout
          case 3: error = VodNetworkPolicyError.tooLarge
          case 4: error = VodNetworkPolicyError.blockedAddress
          case 6: error = VodNetworkPolicyError.unsupportedRoute
          case 7: error = VodNetworkPolicyError.invalidDNSResponse
          default: error = VodNetworkPolicyError.transportUnavailable
          }
          if let error {
            continuation.resume(throwing: error)
          } else {
            continuation.resume(returning: bytes.map { Data(bytes: $0, count: n) } ?? Data())
          }
        }
      }
    } onCancel: {
      token.stop()
    }
  }
}
