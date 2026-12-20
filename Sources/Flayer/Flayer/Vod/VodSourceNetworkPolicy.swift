import CryptoKit
import Darwin
import Foundation

/// Safe for user display/logging: none of these cases contain a URL, address, UA, token or response.
public enum VodNetworkPolicyError: String, Error, Equatable, Sendable {
  case disabled, unknownSource, storage, unreadableSettings, sourceChanged, invalidUserAgent
  case invalidProxy, invalidResolver, conflictingRoutes, importedRouteNotAllowed, unsupportedRoute
  case invalidTarget, resolveFailed, invalidDNSResponse, blockedAddress, refusedRedirect,
    httpFailure
  case timeout, tooLarge, transportUnavailable, cancelled
}

enum VodRouteAddress {
  static func ip(_ value: String) -> String? {
    let text: String
    if value.hasPrefix("[") || value.hasSuffix("]") {
      guard value.hasPrefix("["), value.hasSuffix("]"), value.contains(":") else { return nil }
      text = String(value.dropFirst().dropLast())
    } else {
      text = value
    }
    guard !text.isEmpty, text.utf8.count <= 45, !text.contains("%") else { return nil }
    var v4 = in_addr()
    var v6 = in6_addr()
    var output = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
    if inet_pton(AF_INET, text, &v4) == 1,
      inet_ntop(AF_INET, &v4, &output, socklen_t(output.count)) != nil
    {
      return String(cString: output)
    }
    if inet_pton(AF_INET6, text, &v6) == 1,
      inet_ntop(AF_INET6, &v6, &output, socklen_t(output.count)) != nil
    {
      return String(cString: output)
    }
    return nil
  }
  static func host(_ value: String) -> String? {
    if let ip = ip(value) { return ip }
    guard value.utf8.allSatisfy({ $0 < 128 }), value.count <= 253,
      !value.hasSuffix("."), !value.hasPrefix("."), !value.contains("%")
    else { return nil }
    let lower = value.lowercased()
    let labels = lower.split(separator: ".", omittingEmptySubsequences: false)
    guard !labels.isEmpty,
      labels.allSatisfy({ l in
        !l.isEmpty && l.utf8.count <= 63 && l.first != "-" && l.last != "-"
          && l.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
      }), !labels.allSatisfy({ $0.allSatisfy(\.isNumber) })
    else { return nil }
    return lower
  }
  /// URLComponents reports nil for no port, a bare colon AND an overflowing integer. Never
  /// reinterpret an explicitly malformed proxy/resolver port as the default. Reject encoded
  /// authorities rather than allowing system URL and curl to disagree on a name to resolve.
  static func strictAuthority(_ raw: String, _ c: URLComponents) -> Bool {
    guard let delimiter = raw.range(of: "://") else { return false }
    let a = raw[delimiter.upperBound...].prefix { !"/?#".contains($0) }
    guard !a.isEmpty, !a.contains("@"), !a.contains("%"), !a.contains("\\") else { return false }
    let suffix: Substring
    if a.first == "[" {
      guard let end = a.firstIndex(of: "]") else { return false }
      suffix = a[a.index(after: end)...]
    } else {
      suffix = a.firstIndex(of: ":").map { a[$0...] } ?? a[a.endIndex...]
    }
    if suffix.isEmpty { return c.port == nil }
    let digits = suffix.dropFirst()
    guard suffix.first == ":", (1...5).contains(digits.utf8.count),
      digits.utf8.allSatisfy({ (48...57).contains($0) }), let n = Int(digits),
      (1...65535).contains(n)
    else { return false }
    return c.port == n
  }
  static func parts(_ raw: String) -> URLComponents? {
    guard raw == raw.trimmingCharacters(in: .whitespacesAndNewlines), raw.utf8.count <= 2048,
      raw.utf8.allSatisfy({ (33...126).contains($0) }), !raw.contains("\\"),
      var c = URLComponents(string: raw), strictAuthority(raw, c), let hostValue = c.host,
      host(hostValue) != nil,
      c.user == nil, c.password == nil, c.fragment == nil, c.query == nil,
      c.port.map({ (1...65535).contains($0) }) ?? true
    else { return nil }
    c.scheme = c.scheme?.lowercased()
    return c
  }
}

/// Only one custom route can be active for a source. A proxy resolves origin names itself; do
/// not claim the application's DoH settings apply on the far side. Direct HTTP(S) proxies only,
/// bound to the user's numeric endpoint. No userinfo, PAC, SOCKS or ambient proxy inheritance.
public struct VodSourceNetworkPolicy: Equatable, Codable, Sendable {
  public let userAgent: String?
  public let proxy: URL?
  public let resolver: URL?
  public let resolverBootstrapIP: String?
  static func acceptsUserAgent(_ text: String) -> Bool {
    !text.isEmpty && text == text.trimmingCharacters(in: .whitespaces) && text.utf8.count <= 256
      && text.utf8.allSatisfy { (32...126).contains($0) }
  }
  public init(
    userAgent: String? = nil, proxy: String? = nil, resolver: String? = nil,
    resolverBootstrapIP: String? = nil
  ) throws {
    if let ua = userAgent {
      guard Self.acceptsUserAgent(ua) else { throw VodNetworkPolicyError.invalidUserAgent }
    }
    guard proxy == nil || resolver == nil else { throw VodNetworkPolicyError.conflictingRoutes }
    self.userAgent = userAgent
    if let proxy {
      guard var p = VodRouteAddress.parts(proxy),
        ["http", "https"].contains(p.scheme?.lowercased() ?? ""),
        let h = p.host, VodRouteAddress.ip(h) != nil, p.path.isEmpty || p.path == "/"
      else { throw VodNetworkPolicyError.invalidProxy }
      if p.port == nil { p.port = p.scheme?.lowercased() == "https" ? 443 : 80 }
      guard let u = p.url else { throw VodNetworkPolicyError.invalidProxy }
      self.proxy = u
    } else {
      self.proxy = nil
    }
    if let resolver {
      guard let p = VodRouteAddress.parts(resolver), p.scheme?.lowercased() == "https",
        p.percentEncodedPath.hasPrefix("/"), p.percentEncodedPath.count > 1,
        let host = p.host, let u = p.url
      else { throw VodNetworkPolicyError.invalidResolver }
      let literal = VodRouteAddress.ip(host)
      let bootstrap = resolverBootstrapIP.flatMap(VodRouteAddress.ip) ?? literal
      guard let bootstrap,
        resolverBootstrapIP == nil || resolverBootstrapIP.flatMap(VodRouteAddress.ip) == bootstrap,
        literal == nil || literal == bootstrap
      else { throw VodNetworkPolicyError.invalidResolver }
      self.resolver = u
      self.resolverBootstrapIP = bootstrap
    } else {
      guard resolverBootstrapIP == nil else { throw VodNetworkPolicyError.invalidResolver }
      self.resolver = nil
      self.resolverBootstrapIP = nil
    }
  }
  var customRoute: Bool { proxy != nil || resolver != nil }
  var empty: Bool { !customRoute && userAgent == nil }
  enum CodingKeys: String, CodingKey { case userAgent, proxy, resolver, resolverBootstrapIP }
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    try self.init(
      userAgent: c.decodeIfPresent(String.self, forKey: .userAgent),
      proxy: c.decodeIfPresent(String.self, forKey: .proxy),
      resolver: c.decodeIfPresent(String.self, forKey: .resolver),
      resolverBootstrapIP: c.decodeIfPresent(String.self, forKey: .resolverBootstrapIP))
  }
}

struct VodNetworkPolicyTable: Equatable, Codable, Sendable {
  struct Row: Codable, Equatable, Sendable {
    var binding: String
    var policy: VodSourceNetworkPolicy
  }
  var rows: [String: Row] = [:]
  var unreadable = false
  static var unreadable: Self {
    var t = Self()
    t.unreadable = true
    return t
  }
  init() {}
  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    unreadable = try c.decodeIfPresent(Bool.self, forKey: .unreadable) ?? false
    rows = try c.decode([String: Row].self, forKey: .rows)
    guard rows.count <= 256,
      rows.allSatisfy({
        UUID(uuidString: $0.key)?.uuidString == $0.key && $0.value.binding.count == 64
          && $0.value.binding.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
      })
    else { throw VodNetworkPolicyError.unreadableSettings }
  }
  static func binding(_ source: VodSource) -> String {
    let text =
      source.apiEndpointURL.absoluteString + (source.publicNetworkOnly ? "\nimport" : "\nmanual")
    return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
  }
}
extension FlayerPreferences {
  func networkPolicy(for source: VodSource) throws -> VodSourceNetworkPolicy? {
    guard vodEnabled else { throw VodNetworkPolicyError.disabled }
    guard !vodSourcePolicies.unreadable else { throw VodNetworkPolicyError.unreadableSettings }
    guard let row = vodSourcePolicies.rows[source.id.uuidString] else { return nil }
    // Never silently send a previously protected source over the ordinary route.
    guard allowsVod(.networkPolicy) else { throw VodNetworkPolicyError.disabled }
    guard row.binding == VodNetworkPolicyTable.binding(source) else {
      throw VodNetworkPolicyError.sourceChanged
    }
    guard !source.publicNetworkOnly || !row.policy.customRoute else {
      throw VodNetworkPolicyError.importedRouteNotAllowed
    }
    return row.policy
  }
}
extension FlayerPreferencesStore {
  func setVodNetworkPolicy(sourceID: UUID, policy: VodSourceNetworkPolicy?) throws {
    guard value.allowsVod(.networkPolicy) else { throw VodNetworkPolicyError.disabled }
    guard !value.vodSourcePolicies.unreadable else {
      throw VodNetworkPolicyError.unreadableSettings
    }
    guard let source = value.vodSources.first(where: { $0.id == sourceID }) else {
      throw VodNetworkPolicyError.unknownSource
    }
    if let policy, policy.customRoute && source.publicNetworkOnly {
      throw VodNetworkPolicyError.importedRouteNotAllowed
    }
    var next = value
    if let policy, !policy.empty {
      guard
        next.vodSourcePolicies.rows[sourceID.uuidString] != nil
          || next.vodSourcePolicies.rows.count < 256
      else { throw VodNetworkPolicyError.storage }
      next.vodSourcePolicies.rows[sourceID.uuidString] = .init(
        binding: VodNetworkPolicyTable.binding(source), policy: policy)
    } else {
      next.vodSourcePolicies.rows.removeValue(forKey: sourceID.uuidString)
    }
    do { try commitVodSupply(next) } catch { throw VodNetworkPolicyError.storage }
  }
  /// Explicit user recovery only: dropping damaged routing settings can enable ordinary direct traffic.
  func resetUnreadableVodNetworkPolicies(confirmed: Bool) throws {
    guard confirmed, value.vodEnabled, value.vodSourcePolicies.unreadable else {
      throw VodNetworkPolicyError.disabled
    }
    var next = value
    next.vodSourcePolicies = .init()
    do { try commitVodSupply(next) } catch { throw VodNetworkPolicyError.storage }
  }
}
