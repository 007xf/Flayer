import Foundation
import Testing

@testable import Flayer

private struct RejectVault: VodPanSouTokenStoring {
  func read(for endpoint: VodPanSouEndpoint) throws -> VodPanSouToken? {
    throw VodPanSouError.credentialUnavailable
  }
  func set(_ token: VodPanSouToken?, for endpoint: VodPanSouEndpoint) throws {
    throw VodPanSouError.credentialUnavailable
  }
  func remove(_ rejected: VodPanSouToken, for endpoint: VodPanSouEndpoint) throws {
    throw VodPanSouError.credentialUnavailable
  }
}
private actor HeldPan: VodPanSouTransporting {
  var count = 0, waiter: CheckedContinuation<VodPanSouReply, Never>?
  func exchange(_ request: URLRequest, limit: Int) async throws -> VodPanSouReply {
    count += 1
    return await withCheckedContinuation { waiter = $0 }
  }
  func resume() {
    waiter?.resume(
      returning: .init(status: 200, data: Data(#"{"status":"ok","auth_enabled":false}"#.utf8)))
    waiter = nil
  }
}
@MainActor
@Suite("VOD unified settings integration without UI or user state")
struct VodUnifiedPreferencesTests {
  @Test func playerAndSubscriptionsUseAttachedStoreNotGlobalOrSecondSetOfFlags() throws {
    let d = try ArtworkTestSupport.scratchFolder("vod-global-settings")
    defer { try? FileManager.default.removeItem(at: d) }
    let p = FlayerPreferencesStore(fileURL: d.appendingPathComponent("prefs.json"))
    p.value.vodEnabled = true
    let lib = MediaLibrary(
      databaseURL: d.appendingPathComponent("library.sqlite"), drives: RemoteDriveRegistry())
    let c = PlaybackCoordinator(
      configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
      playlist: PlaylistStore(fileURL: d.appendingPathComponent("list.json")), library: lib)
    let s = FlayerSession(controller: c)
    s.attachedPreferences = p
    #expect(VodPlayerFeature.allCases.allSatisfy { !s.vodPlayback.enabled($0) })
    #expect(!s.vod.discovery.isOn(.calendar) && !s.vod.discovery.isOn(.subscriptions))
    try p.setVodFeature(.skipPoints, enabled: true)
    try p.setVodFeature(.midrollSkips, enabled: true)
    #expect(s.vodPlayback.enabled(.midrollSkips) && !s.vodPlayback.enabled(.seriesRate))
    try s.vod.discovery.setEnabled(.popular, true)
    #expect(
      p.value.allowsVod(.homeRankings) && s.vod.discovery.isOn(.calendar)
        && s.vod.discovery.isOn(.popular))
    try s.vod.discovery.setEnabled(.upgrades, true)
    #expect(!s.vod.discovery.isOn(.upgrades))
    try p.setVodFeature(.seriesSubscriptions, enabled: true)
    #expect(s.vod.discovery.isOn(.upgrades))
    s.vodPlayerFeatureEnabled = { $0 == .seriesRate }
    #expect(s.vodPlayback.enabled(.seriesRate) && !s.vodPlayback.enabled(.midrollSkips))
    p.value.vodEnabled = false
    #expect(
      !s.vodPlayback.enabled(.seriesRate) && !s.vod.discovery.isOn(.calendar)
        && !s.vod.discovery.isOn(.upgrades))
  }
  @Test func storedEndpointNeverPortableAndRevokedClientDoesNotReviveAfterReenableOrChange()
    async throws
  {
    let d = try ArtworkTestSupport.scratchFolder("vod-revoke")
    defer { try? FileManager.default.removeItem(at: d) }
    let p = FlayerPreferencesStore(fileURL: d.appendingPathComponent("prefs.json"))
    let transport = HeldPan()
    #expect(p.value.vodPanSouEndpoint == nil)
    #expect(throws: VodPanSouError.disabled) {
      _ = try p.openVodPanSouClient(vault: RejectVault(), transport: transport)
    }
    p.value.vodEnabled = true
    try p.setVodFeature(.panSou, enabled: true)
    #expect(throws: VodPanSouError.invalidEndpoint) {
      _ = try p.openVodPanSouClient(vault: RejectVault(), transport: transport)
    }
    #expect(throws: VodPanSouError.invalidEndpoint) {
      try p.setVodPanSouEndpoint("https://name:pwd@host.invalid")
    }
    try p.setVodPanSouEndpoint("https://pan-a.invalid/")
    let client = try p.openVodPanSouClient(vault: RejectVault(), transport: transport)
    let operation = Task { try await client.health() }
    for _ in 0..<200 where await transport.count == 0 {
      try await Task.sleep(nanoseconds: 5_000_000)
    }
    try #require(await transport.count == 1)
    try p.setVodPanSouEndpoint("https://pan-b.invalid")
    await transport.resume()
    await #expect(throws: VodPanSouError.disabled) { _ = try await operation.value }
    let b = try p.openVodPanSouClient(vault: RejectVault(), transport: transport)
    try p.setVodFeature(.panSou, enabled: false)
    try p.setVodFeature(.panSou, enabled: true)
    await #expect(throws: VodPanSouError.disabled) { _ = try await b.health() }
    await #expect(throws: VodPanSouError.disabled) { _ = try await client.health() }
    #expect(await transport.count == 1)
    let reopened = FlayerPreferencesStore(fileURL: d.appendingPathComponent("prefs.json"))
    #expect(reopened.value.vodPanSouEndpoint?.baseURL.host == "pan-b.invalid")
    let f = d.appendingPathComponent("export.json")
    try p.export(to: f)
    let blob = try String(contentsOf: f)
    #expect(
      !blob.contains("pan-b.invalid") && !blob.contains("vodPanSouEndpoint")
        && !blob.contains("vodFeatures"))
  }
}
