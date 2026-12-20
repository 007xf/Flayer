import Foundation
import Testing

@testable import Flayer

@MainActor
@Suite("VOD opt-ins, isolated routing, DNS and single-command hotkey")
struct VodFeaturePolicyTests {
  nonisolated private static let cms = Data(
    #"{"code":1,"page":1,"pagecount":1,"list":[{"vod_id":"9","vod_name":"Local Fixture"}]}"#.utf8)
  private func file() throws -> (URL, FlayerPreferencesStore) {
    let dir = try ArtworkTestSupport.scratchFolder("vod-policy")
    return (dir, FlayerPreferencesStore(fileURL: dir.appendingPathComponent("prefs.json")))
  }
  @Test func defaultMasterOffAndNewSubfeaturesStayOffWhenMasterAloneEnabled() throws {
    var s = try JSONDecoder().decode(FlayerPreferences.self, from: Data("{}".utf8))
    #expect(VodFeature.allCases.allSatisfy { !s.allowsVod($0) })
    s.vodEnabled = true
    #expect(VodFeature.allCases.allSatisfy { !s.allowsVod($0) })
    s.setVodOptIn(.sourceFeeds, to: true)
    #expect(s.vodSupply.options.subscriptionsEnabled)
    s.setVodOptIn(.midrollSkips, to: true)
    #expect(!s.allowsVod(.midrollSkips))
    s.setVodOptIn(.skipPoints, to: true)
    #expect(s.allowsVod(.midrollSkips))
    s.setVodOptIn(.subscriptionUpgrades, to: true)
    #expect(!s.allowsVod(.subscriptionUpgrades))
    s.setVodOptIn(.seriesSubscriptions, to: true)
    #expect(s.allowsVod(.subscriptionUpgrades))
    #expect(s.vodSupply.options.hideAdult)
    s.setVodOptIn(.includeAdultResults, to: true)
    #expect(!s.vodSupply.options.hideAdult)
    s.vodEnabled = false
    #expect(VodFeature.allCases.allSatisfy { !s.allowsVod($0) })
  }
  @Test func configurationRejectsSecretsHeaderInjectionAndAmbiguousRoutes() throws {
    for x in [
      "", " Foo", "Foo ", "A\r\nX: y", "A\tB", "A\u{7f}B", String(repeating: "A", count: 257),
    ] {
      #expect(throws: VodNetworkPolicyError.invalidUserAgent) {
        _ = try VodSourceNetworkPolicy(userAgent: x)
      }
    }
    for x in [
      "socks5://127.0.0.1:19555", "http://a:b@127.0.0.1:19555", "http://127.0.0.1:0",
      "http://127.0.0.1:65536", "http://proxy.example.net", "http://127.0.0.1/pac",
      "https://127.0.0.1/?key=abc", "http://127.0.0.1:99999999999999999999999", "http://127.0.0.1:",
      "http://%31%32%37.0.0.1:80",
    ] {
      #expect(throws: VodNetworkPolicyError.invalidProxy) {
        _ = try VodSourceNetworkPolicy(proxy: x)
      }
    }
    for x in [
      "http://example.net/dns-query", "https://a:b@example.net/dns-query",
      "https://example.net/dns-query?key=abc", "https://example.net",
      "https://host.net:999999999999999999999/dns",
    ] {
      #expect(throws: VodNetworkPolicyError.invalidResolver) {
        _ = try VodSourceNetworkPolicy(resolver: x, resolverBootstrapIP: "127.0.0.1")
      }
    }
    #expect(throws: VodNetworkPolicyError.invalidResolver) {
      _ = try VodSourceNetworkPolicy(resolver: "https://named.example.net/dns-query")
    }
    #expect(throws: VodNetworkPolicyError.invalidResolver) {
      _ = try VodSourceNetworkPolicy(
        resolver: "https://127.0.0.1/dns-query", resolverBootstrapIP: "127.0.0.2")
    }
    #expect(throws: VodNetworkPolicyError.conflictingRoutes) {
      _ = try VodSourceNetworkPolicy(
        proxy: "http://127.0.0.1", resolver: "https://127.0.0.1/dns-query")
    }
    #expect(try VodSourceNetworkPolicy(proxy: "http://[::1]").proxy?.port == 80)
    #expect(try VodSourceNetworkPolicy(proxy: "https://127.0.0.1").proxy?.port == 443)
    #expect(
      try VodSourceNetworkPolicy(resolver: "HTTPS://127.0.0.1/dns-query").resolver?.scheme
        == "https")
  }
  @Test func localOnlyPerSourceBindingPersistenceAndExplicitRecovery() throws {
    let (dir, p) = try file()
    defer { try? FileManager.default.removeItem(at: dir) }
    let s = try VodSource(address: "https://alpha.example.net")
    var other = try VodSource(address: "https://beta.example.net")
    p.value.vodEnabled = true
    p.value.vodSources = [s, other]
    let policy = try VodSourceNetworkPolicy(
      userAgent: "Local-Fixture/42", proxy: "http://127.0.0.1:12345")
    #expect(throws: VodNetworkPolicyError.disabled) {
      try p.setVodNetworkPolicy(sourceID: s.id, policy: policy)
    }
    try p.setVodFeature(.networkPolicy, enabled: true)
    try p.setVodNetworkPolicy(sourceID: s.id, policy: policy)
    let reopened = FlayerPreferencesStore(fileURL: dir.appendingPathComponent("prefs.json"))
    #expect(try reopened.value.networkPolicy(for: s) == policy)
    #expect(try reopened.value.networkPolicy(for: other) == nil)
    var changed = try VodSource(id: s.id, address: "https://new.example.net")
    #expect(throws: VodNetworkPolicyError.sourceChanged) {
      _ = try p.value.networkPolicy(for: changed)
    }
    changed.baseURL = s.baseURL
    changed.publicNetworkOnly = true
    #expect(throws: VodNetworkPolicyError.sourceChanged) {
      _ = try p.value.networkPolicy(for: changed)
    }
    other.publicNetworkOnly = true
    p.value.vodSources[1] = other
    #expect(throws: VodNetworkPolicyError.importedRouteNotAllowed) {
      try p.setVodNetworkPolicy(sourceID: other.id, policy: policy)
    }
    try p.setVodFeature(.networkPolicy, enabled: false)
    #expect(throws: VodNetworkPolicyError.disabled) { _ = try p.value.networkPolicy(for: s) }
    let out = dir.appendingPathComponent("portable.json")
    try p.export(to: out)
    let text = try String(contentsOf: out)
    #expect(
      !text.contains("Local-Fixture") && !text.contains("vodSourcePolicies")
        && !text.contains("vodBossShortcut"))
    let path = dir.appendingPathComponent("prefs.json")
    var json = try #require(
      JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
    json["vodSourcePolicies"] = ["rows": ["bogus": ["x": 22]]]
    try JSONSerialization.data(withJSONObject: json).write(to: path)
    let broken = FlayerPreferencesStore(fileURL: path)
    #expect(throws: VodNetworkPolicyError.unreadableSettings) {
      _ = try broken.value.networkPolicy(for: s)
    }
    #expect(throws: VodNetworkPolicyError.disabled) {
      try broken.resetUnreadableVodNetworkPolicies(confirmed: false)
    }
    try broken.resetUnreadableVodNetworkPolicies(confirmed: true)
    #expect(try broken.value.networkPolicy(for: s) == nil)
  }
  private final class Registry: VodBossRegistering {
    var chord: VodBossShortcut?, action: (@MainActor () -> Void)?, retired: (@MainActor () -> Void)?
    var conflict: VodBossShortcut?
    var additions = 0
    func register(_ chord: VodBossShortcut, pressed: @escaping @MainActor () -> Void) throws {
      if conflict == chord { throw VodBossError.shortcutInUse }
      additions += 1
      self.chord = chord
      action = pressed
    }
    func unregister() {
      chord = nil
      retired = action ?? retired
      action = nil
    }
  }
  @Test func hotkeyDefaultOffRegisterOnceRollBackOnConflictAndStopStaleEvents() throws {
    let (dir, p) = try file()
    defer { try? FileManager.default.removeItem(at: dir) }
    let registry = Registry()
    var hides = 0
    let cmd = VodBossCommand(registry: registry, preferences: { p.value }, hide: { hides += 1 })
    p.vodBossCommand = cmd
    let chord = try VodBossShortcut(keyCode: 11, modifiers: 6)
    let another = try VodBossShortcut(keyCode: 1, modifiers: 6)
    #expect(throws: VodBossError.invalidShortcut) {
      _ = try VodBossShortcut(keyCode: 11, modifiers: 1)
    }
    #expect(throws: VodBossError.invalidShortcut) {
      _ = try VodBossShortcut(keyCode: 53, modifiers: 6)
    }
    #expect(throws: VodBossError.disabled) { try p.setVodBossShortcut(chord) }
    p.value.vodEnabled = true
    try p.setVodFeature(.bossKey, enabled: true)
    #expect(registry.additions == 0)
    try p.setVodBossShortcut(chord)
    #expect(registry.chord == chord && registry.additions == 1)
    try cmd.refresh(p.value)
    #expect(registry.additions == 1)
    registry.action?()
    #expect(hides == 1)
    registry.conflict = another
    #expect(throws: VodBossError.shortcutInUse) { try p.setVodBossShortcut(another) }
    #expect(p.value.vodBossShortcut == chord && registry.chord == chord)
    try p.setVodFeature(.bossKey, enabled: false)
    #expect(registry.chord == nil)
    registry.retired?()
    #expect(hides == 1)
  }

  @Test func actualLoopbackExplicitProxyCarriesOnlyChosenUAAndNeverFollowsRedirectOrRetries429()
    async throws
  {
    let (dir, p) = try file()
    defer { try? FileManager.default.removeItem(at: dir) }
    let server = try LoopbackHTTPServer { _ in .init(body: Self.cms) }
    let base = try await server.start()
    defer { server.stop() }
    let s = try VodSource(address: "http://nonresolving.invalid")
    let ua = "Flayer-Fixture/1"
    p.value.vodEnabled = true
    p.value.vodSources = [s]
    try p.setVodFeature(.networkPolicy, enabled: true)
    try p.setVodNetworkPolicy(
      sourceID: s.id, policy: .init(userAgent: ua, proxy: base.absoluteString))
    let store = VodStore(
      preferences: { p },
      library: MediaLibrary(databaseURL: dir.appendingPathComponent("lib.sqlite")),
      automaticSourceMaintenance: false)
    #expect(await store.testSource(id: s.id).value != nil)
    let first = try #require(server.requests.first)
    #expect(
      first.target.hasPrefix("http://nonresolving.invalid/") && first.header("User-Agent") == ua
        && first.header("Authorization") == nil && first.header("Cookie") == nil)
    var client = VodCMSClient()
    client.sourcePolicy = { _ in
      try VodSourceNetworkPolicy(userAgent: ua, proxy: base.absoluteString)
    }
    let items = try await client.search(source: s, query: "sample").items
    #expect(items.first?.name == "Local Fixture")
    server.setRoute { _ in .redirect("/not-followed") }
    await #expect(throws: VodNetworkPolicyError.refusedRedirect) {
      _ = try await client.search(source: s, query: "x")
    }
    server.setRoute { _ in .init(status: 429) }
    await #expect(throws: VodClientError.httpStatus(429)) {
      _ = try await client.search(source: s, query: "x")
    }
    #expect(server.requests.count == 4)
    try p.setVodFeature(.networkPolicy, enabled: false)
    #expect(await store.testSource(id: s.id).value == .unreachable)
    #expect(server.requests.count == 4)
  }
  @Test func archivedSourcesKeepPublicSocketBoundaryEvenWithTypedOverride() async throws {
    let server = try LoopbackHTTPServer { _ in .init(body: Self.cms) }
    let url = try await server.start()
    defer { server.stop() }
    var s = try VodSource(address: url.absoluteString)
    s.publicNetworkOnly = true
    var c = VodCMSClient()
    c.sourcePolicy = { _ in try VodSourceNetworkPolicy(userAgent: "Imported-Fake/12") }
    await #expect(throws: VodClientError.unsupportedEndpoint) {
      _ = try await c.search(source: s, query: "x")
    }
    #expect(server.requests.isEmpty)
    #if DEBUG
      c.publicTransport = VodPublicMetadataTransport(loopbackFixture: url)
      #expect(try await c.search(source: s, query: "x").items.first?.importedPublicSource == true)
      #expect(server.requests.first?.header("User-Agent") == "Imported-Fake/12")
    #endif
    server.clearRequests()
    c.sourcePolicy = { _ in try VodSourceNetworkPolicy(proxy: url.absoluteString) }
    await #expect(throws: VodNetworkPolicyError.importedRouteNotAllowed) {
      _ = try await c.search(source: s, query: "x")
    }
    #expect(server.requests.isEmpty)
  }
}

extension VodFeaturePolicyTests {
  fileprivate actor Trace {
    var requests = [VodPinnedRequest]()
    func record(_ r: VodPinnedRequest) { requests.append(r) }
    func read() -> [VodPinnedRequest] { requests }
  }
  nonisolated private static func answer(
    _ q: Data, _ ipBytes: [UInt8]?, name: [UInt8] = [0xc0, 12]
  ) -> Data {
    var a = Array(q)
    a[2] = 0x81
    a[3] = 0x80
    if let ipBytes {
      a[7] = 1
      a += name
      a += [0, q[q.count - 3], 0, 1, 0, 0, 0, 1, 0, UInt8(ipBytes.count)]
      a += ipBytes
    }
    return Data(a)
  }
  @Test func dohQueriesOnlyConfiguredServerUsesNoSystemFallbackOrHeadersAndPinsOrigin() async throws
  {
    let host = "catalog.fixture-domain.net"
    let s = try VodSource(address: "https://" + host)
    let p = try VodSourceNetworkPolicy(
      userAgent: "Local-UA", resolver: "https://resolver.fixture-domain.net:4443/dns-query",
      resolverBootstrapIP: "127.0.0.1")
    let url = try #require(VodCMSClient.searchURL(for: s, query: "example"))
    let trace = Trace()
    let tr = VodPolicyTransport(load: { r in
      await trace.record(r)
      if r.kind == .resolver {
        let q = try #require(r.body)
        if q[q.count - 3] == 1 { return Self.answer(q, nil) }
        return Self.answer(q, [0x26, 0x06, 0x47, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1])
      }
      return Self.cms
    })
    #expect(
      try await tr.get(source: s, url: url, policy: p, userAgent: "Local-UA", timeout: 2, cap: 8192)
        == Self.cms)
    let rr = await trace.read()
    #expect(rr.count == 3)
    #expect(
      rr[0].kind == .resolver && rr[0].peerIP == "127.0.0.1" && rr[0].port == 4443
        && rr[0].peerHost == "resolver.fixture-domain.net")
    #expect(rr[0].url.query == nil && rr[0].userAgent != "Local-UA" && rr[0].cap == 65535)
    #expect(
      rr[2].kind == .origin && rr[2].peerHost == host && rr[2].peerIP == "2606:4700::1"
        && rr[2].url == url && rr[2].userAgent == "Local-UA")
    #expect(rr[2].timeout <= rr[0].timeout)
  }
  @Test func dohBlocksPrivateAnswersUnrelatedDataAndLocalQueriesBeforeOrigin() async throws {
    let src = try VodSource(address: "https://fixture-domain.net")
    let local = try VodSource(address: "http://office.local")
    let resolver = try VodSourceNetworkPolicy(resolver: "https://127.0.0.1/dns-query")
    let trace = Trace()
    let transport = VodPolicyTransport(load: { r in
      await trace.record(r)
      let q = try #require(r.body)
      return Self.answer(q, [127, 0, 0, 1])
    })
    let url = try #require(VodCMSClient.searchURL(for: src, query: "irrelevant"))
    await #expect(throws: VodNetworkPolicyError.blockedAddress) {
      _ = try await transport.get(
        source: src, url: url, policy: resolver, userAgent: "Fixture", timeout: 3, cap: 8192)
    }
    let ll = try #require(VodCMSClient.searchURL(for: local, query: "unused"))
    await #expect(throws: VodNetworkPolicyError.invalidTarget) {
      _ = try await transport.get(
        source: local, url: ll, policy: resolver, userAgent: "Fixture", timeout: 3, cap: 8192)
    }
    await #expect(throws: VodNetworkPolicyError.invalidTarget) {
      _ = try await transport.get(
        source: src, url: ll, policy: resolver, userAgent: "Fixture", timeout: 3, cap: 8192)
    }
    #expect(await trace.read().count == 1)
    let q = try VodDNSMessage.query("fixture-domain.net", type: 1)
    let unrelated = [UInt8(5)] + Array("other".utf8) + [0]
    #expect(
      try VodDNSMessage.addresses(
        Self.answer(q, [93, 1, 2, 3], name: unrelated), host: "fixture-domain.net", type: 1
      ).isEmpty)
    var malformed = Array(Self.answer(q, [93, 1, 2, 3]))
    malformed[q.count] = 0xc0
    malformed[q.count + 1] = UInt8(q.count)
    #expect(throws: VodNetworkPolicyError.invalidDNSResponse) {
      _ = try VodDNSMessage.addresses(Data(malformed), host: "fixture-domain.net", type: 1)
    }
    var alias = Array(q)
    alias[2] = 0x81
    alias[3] = 0x80
    alias[7] = 2
    let owner = Array("cdn".utf8)
    let rname = [UInt8(3)] + owner + [0xc0, 12]
    alias += [0xc0, 12, 0, 5, 0, 1, 0, 0, 0, 1, 0, UInt8(rname.count)] + rname
    alias += rname + [0, 1, 0, 1, 0, 0, 0, 1, 0, 4, 94, 1, 2, 3]
    #expect(
      try VodDNSMessage.addresses(Data(alias), host: "fixture-domain.net", type: 1) == ["94.1.2.3"])
  }
  @Test func dnsTransportFailureStaysPrivateAndLiteralOriginUsesRealPinnedSocket() async throws {
    let s = try VodSource(address: "https://catalog.fixture-domain.net")
    let p = try VodSourceNetworkPolicy(resolver: "https://127.0.0.1/dns-query")
    let tr = VodPolicyTransport(load: { _ in throw VodNetworkPolicyError.transportUnavailable })
    let u = try #require(VodCMSClient.detailURL(for: s, ids: ["9"]))
    await #expect(throws: VodNetworkPolicyError.transportUnavailable) {
      _ = try await tr.get(
        source: s, url: u, policy: p, userAgent: "Fixture", timeout: 2, cap: 1024)
    }
    let server = try LoopbackHTTPServer { _ in .init(body: Self.cms) }
    let base = try await server.start()
    defer { server.stop() }
    let local = try VodSource(address: base.absoluteString)
    let lu = try #require(VodCMSClient.detailURL(for: local, ids: ["9"]))
    #expect(
      try await VodPolicyTransport().get(
        source: local, url: lu, policy: p, userAgent: "literal-UA", timeout: 2, cap: 8192)
        == Self.cms)
    #expect(
      server.requests.count == 1 && server.requests.first?.header("User-Agent") == "literal-UA")
    let hostile = VodPinnedRequest(
      kind: .origin, url: lu, userAgent: "Fixture", proxy: nil, peerHost: "127.0.0.1",
      peerIP: "127.0.0.2", port: UInt16(base.port!), body: nil, timeout: 2, cap: 8192)
    await #expect(throws: VodNetworkPolicyError.blockedAddress) {
      _ = try await VodPolicyTransport.perform(hostile)
    }
    #expect(server.requests.count == 1)
  }
}

extension VodFeaturePolicyTests {
  private actor Revocation {
    var active = true
    func stop() { active = false }
    func check() throws { if !active { throw VodNetworkPolicyError.disabled } }
  }
  @Test func disablingWhileDNSPendingNeverStartsAnOriginRequest() async throws {
    let s = try VodSource(address: "https://fixture-domain.net")
    let p = try VodSourceNetworkPolicy(resolver: "https://127.0.0.1/dns-query")
    let gate = Revocation()
    let trace = Trace()
    let transport = VodPolicyTransport(load: { r in
      await trace.record(r)
      await gate.stop()
      return Self.answer(try #require(r.body), [94, 1, 2, 3])
    })
    let u = try #require(VodCMSClient.detailURL(for: s, ids: ["1"]))
    await #expect(throws: VodNetworkPolicyError.disabled) {
      _ = try await transport.get(
        source: s, url: u, policy: p, userAgent: "Fixture", timeout: 1, cap: 4096,
        authorized: { try await gate.check() })
    }
    #expect(await trace.read().map(\.kind) == [.resolver])
  }
}

extension VodFeaturePolicyTests {
  @Test func injectedClientDefaultUserAgentIsRecheckedBeforeEveryTransport() async throws {
    let s = try VodSource(address: "https://fixture.invalid")
    var c = VodCMSClient(userAgent: "Invalid\nValue")
    c.sourcePolicy = { _ in try VodSourceNetworkPolicy(proxy: "http://127.0.0.1:1") }
    await #expect(throws: VodNetworkPolicyError.invalidUserAgent) {
      _ = try await c.search(source: s, query: "fixture")
    }
    c.sourcePolicy = { _ in nil }
    await #expect(throws: VodNetworkPolicyError.invalidUserAgent) {
      _ = try await c.search(source: s, query: "fixture")
    }
  }
}
