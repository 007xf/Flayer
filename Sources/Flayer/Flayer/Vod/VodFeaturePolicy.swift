import Foundation

/// The VOD master still controls the pre-existing hand-entered CMS search. Every optional
/// feature below requires an explicit local opt-in. includeAdultResults is the permission
/// to relax the default filter, not permission to enable filtering.
public enum VodFeature: String, Codable, CaseIterable, Sendable {
  case sourceImport, sourceFeeds, sourceHealth, sourceExplanations, variantSearch,
    includeAdultResults, categoryBrowse, streamSearch
  case seriesSubscriptions, subscriptionPreferences, subscriptionUpgrades, upcomingSubscriptions,
    homeRankings, panSou
  case hlsEdits, skipPoints, midrollSkips, skipPointTransfer, autoNextEpisode, seriesRate, anime4K,
    networkPolicy, bossKey
  case creatorSubscriptions

  fileprivate var isSupply: Bool {
    switch self {
    case .sourceImport, .sourceFeeds, .sourceHealth, .sourceExplanations, .variantSearch,
      .includeAdultResults, .categoryBrowse, .streamSearch:
      return true
    default: return false
    }
  }
  /// Effective availability also requires this opt-in; disabling it preserves the child's setting.
  public var parent: VodFeature? {
    switch self {
    case .sourceFeeds: return .sourceImport
    case .midrollSkips, .skipPointTransfer: return .skipPoints
    case .subscriptionPreferences, .subscriptionUpgrades, .upcomingSubscriptions:
      return .seriesSubscriptions
    default: return nil
    }
  }
}

/// Raw and public builds have no edition default. The master switch always remains authoritative.
func vodEditionDefaults(infoDictionary: [String: Any]?) -> Set<VodFeature> {
  (infoDictionary?["FlayerEdition"] as? String) == "full" ? [.hlsEdits] : []
}

struct VodFeatureSelection: Codable, Equatable, Sendable {
  private var flags: Set<VodFeature> = []
  var editionDefaults: Set<VodFeature> = [] // Runtime only; never encoded.
  var nonempty: Self? { flags.isEmpty ? nil : self }
  init() {}
  init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    let values = try container.decode([String].self)
    flags = Set(values.compactMap(VodFeature.init(rawValue:)).filter { !$0.isSupply })
  }
  func encode(to encoder: Encoder) throws {
    var c = encoder.singleValueContainer()
    try c.encode(flags.map(\.rawValue).sorted())
  }
  func contains(_ f: VodFeature) -> Bool { flags.contains(f) }
  mutating func set(_ f: VodFeature, to b: Bool) {
    guard !f.isSupply else { return }
    if b { flags.insert(f) } else { flags.remove(f) }
  }
}

extension FlayerPreferences {
  func featureOptedIn(_ f: VodFeature) -> Bool {
    let o = vodSupply.options
    switch f {
    case .sourceImport: return o.importEnabled
    case .sourceFeeds: return o.subscriptionsEnabled
    case .sourceHealth: return o.healthEnabled
    case .sourceExplanations: return o.explanationsEnabled
    case .variantSearch: return o.variantSearch
    case .includeAdultResults: return !o.hideAdult
    case .categoryBrowse: return o.browsingEnabled
    case .streamSearch: return o.streamSearchResults
    default:
      if vodFeaturesDeclined?.contains(f) == true { return false }
      return vodFeatures.contains(f) || vodFeatures.editionDefaults.contains(f)
    }
  }
  func allowsVod(_ f: VodFeature) -> Bool {
    vodEnabled && featureOptedIn(f) && (f.parent.map(featureOptedIn) ?? true)
  }
  mutating func setVodOptIn(_ f: VodFeature, to b: Bool) {
    switch f {
    case .sourceImport: vodSupply.options.importEnabled = b
    case .sourceFeeds: vodSupply.options.subscriptionsEnabled = b
    case .sourceHealth: vodSupply.options.healthEnabled = b
    case .sourceExplanations: vodSupply.options.explanationsEnabled = b
    case .variantSearch: vodSupply.options.variantSearch = b
    case .includeAdultResults: vodSupply.options.hideAdult = !b
    case .categoryBrowse: vodSupply.options.browsingEnabled = b
    case .streamSearch: vodSupply.options.streamSearchResults = b
    default:
      vodFeatures.set(f, to: b)
      var declined = vodFeaturesDeclined ?? .init()
      declined.set(f, to: !b)
      vodFeaturesDeclined = declined.nonempty
    }
  }
}
enum VodPreset: Sendable {
  /// Streamed search, line explanations, skip points and per-series playback rate only.
  case recommended
}

extension FlayerPreferencesStore {
  /// One explicit action, one durable write. Never enables the master or adds any sources.
  func applyVodPreset(_ preset: VodPreset) throws {
    guard value.vodEnabled else { throw VodSupplyError.disabled }
    var next = value
    switch preset {
    case .recommended:
      for feature in [VodFeature.streamSearch, .sourceExplanations, .skipPoints, .seriesRate] {
        next.setVodOptIn(feature, to: true)
      }
    }
    try commitVodSupply(next)
  }

  func setVodFeature(_ f: VodFeature, enabled: Bool) throws {
    var next = value
    next.setVodOptIn(f, to: enabled)
    do { try commitVodSupply(next) } catch { throw VodNetworkPolicyError.storage }
  }
}
