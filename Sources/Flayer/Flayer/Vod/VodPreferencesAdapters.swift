import Foundation

extension VodFollowFeature {
  var appFeature: VodFeature {
    switch self {
    case .subscriptions: return .seriesSubscriptions
    case .preferences: return .subscriptionPreferences
    case .upgrades: return .subscriptionUpgrades
    case .upcoming: return .upcomingSubscriptions
    case .calendar, .popular: return .homeRankings
    }
  }
  static let appCases: [Self] = [
    .subscriptions, .preferences, .upgrades, .upcoming, .calendar, .popular,
  ]
}
extension VodPlayerFeature {
  var appFeature: VodFeature {
    switch self {
    case .hlsEdits: return .hlsEdits
    case .skipPoints: return .skipPoints
    case .midrollSkips: return .midrollSkips
    case .skipPointTransfer: return .skipPointTransfer
    case .autoNextEpisode: return .autoNextEpisode
    case .seriesRate: return .seriesRate
    case .anime4K: return .anime4K
    }
  }
}

/// An instance-specific one-way grant, independent of the lifetime of anyone holding its client.
/// An old client never gains access again when the user switches servers or turns the feature back on.
private final class VodPanSouGrant: @unchecked Sendable {
  private let lock = NSLock()
  private var active = true
  func revoke() {
    lock.lock()
    active = false
    lock.unlock()
  }
  func read() -> VodPanSouGate {
    lock.lock()
    defer { lock.unlock() }
    return .init(masterEnabled: active, featureEnabled: active)
  }
}
@MainActor final class VodPanSouOwner {
  private var grant: VodPanSouGrant?, client: VodPanSouClient?
  func open(
    endpoint: VodPanSouEndpoint, vault: any VodPanSouTokenStoring,
    transport: any VodPanSouTransporting,
    writer: (any VodPanSouAuthorizedWriter)?
  ) -> VodPanSouClient {
    close()
    let fresh = VodPanSouGrant()
    let client = VodPanSouClient(
      endpoint: endpoint, gate: { fresh.read() }, vault: vault, transport: transport, writer: writer
    )
    grant = fresh
    self.client = client
    return client
  }
  func close() {
    grant?.revoke()
    grant = nil  // synchronous, before detached actor can see changed preferences
    if let client { Task { await client.deactivate() } }
    client = nil
  }
  deinit {
    grant?.revoke()
    if let client { Task { await client.deactivate() } }
  }
}
extension FlayerPreferencesStore {
  /// The endpoint alone is local machine configuration (no credentials or search data).
  func setVodPanSouEndpoint(_ raw: String?) throws {
    guard raw == nil || value.allowsVod(.panSou) else { throw VodPanSouError.disabled }
    var p = value
    p.vodPanSouEndpoint = try raw.map { try VodPanSouEndpoint($0) }
    do { try commitVodSupply(p) } catch { throw VodNetworkPolicyError.storage }
  }
  /// Opening a new connection invalidates the previous one, including a previous writer/identity.
  func openVodPanSouClient(
    vault: any VodPanSouTokenStoring = VodPanSouKeychain(),
    transport: any VodPanSouTransporting = VodPanSouHTTP(),
    writer: (any VodPanSouAuthorizedWriter)? = nil
  ) throws -> VodPanSouClient {
    guard value.allowsVod(.panSou) else { throw VodPanSouError.disabled }
    guard let endpoint = value.vodPanSouEndpoint else { throw VodPanSouError.invalidEndpoint }
    let owner = vodPanSouOwner ?? VodPanSouOwner()
    vodPanSouOwner = owner
    return owner.open(endpoint: endpoint, vault: vault, transport: transport, writer: writer)
  }
}
