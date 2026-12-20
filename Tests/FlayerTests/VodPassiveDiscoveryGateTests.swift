import Foundation
import Testing

@testable import Flayer

@MainActor @Suite("Ordinary VOD playback does not open an unrequested subscription database")
struct VodPassiveDiscoveryGateTests {
  enum Hook: String, CaseIterable, Sendable {
    case selectLine, opened, finished, deliberateReadControl
  }

  @Test(arguments: Hook.allCases)
  func masterAloneLeavesCorruptPrivateSnapshotUntouchedUntilExplicitGrant(_ hook: Hook) throws {
    let dir = try ArtworkTestSupport.scratchFolder("vod-discovery-off")
    defer { try? FileManager.default.removeItem(at: dir) }
    let p = FlayerPreferencesStore(fileURL: dir.appendingPathComponent("prefs.json"))
    p.value.vodEnabled = true
    p.value.persistHistory = true
    let libraryURL = dir.appendingPathComponent("library.sqlite")
    let followFile = libraryURL.appendingPathExtension("vod-follow.sqlite")
    // Use valid SQLite and the correct table but an invalid encoded snapshot. A non-SQLite file is
    // not a reliable detector because tableExists can interpret a SQLite error as a missing table.
    let fixture = try SQLiteDatabase(path: followFile.path)
    try fixture.execute(
      "CREATE TABLE vod_follow_snapshot(id INTEGER PRIMARY KEY, revision INTEGER NOT NULL, payload BLOB NOT NULL)"
    )
    try fixture.execute("INSERT INTO vod_follow_snapshot VALUES(1, 1, X'FF')")
    fixture.close()
    let sentinel = try Data(contentsOf: followFile)
    let store = VodStore(
      preferences: { p }, library: MediaLibrary(databaseURL: libraryURL),
      automaticSourceMaintenance: false)
    let title = VodTitle(
      id: "fixture", titleKey: "fixture", title: "Fixture", year: 2025, offers: [])
    let url = try #require(
      VodURLCodec.encode(.init(titleKey: "fixture", episodeNumber: 1, displayName: "Fixture")))
    switch hook {
    case .selectLine: #expect(store.subscriptionLine(for: title, episode: 1) == nil)
    case .opened, .finished: store.recordSubscriptionPlayback(for: url, finished: hook == .finished)
    case .deliberateReadControl:
      // Positive control for this read detector: intentionally opening the corrupt file latches
      // a storage error. It must remain unusable below, proving an ordinary hook did not just
      // read the untouched file without changing its bytes.
      _ = store.discovery
    }
    #expect(try Data(contentsOf: followFile) == sentinel)
    try FileManager.default.moveItem(
      at: followFile, to: dir.appendingPathComponent("sentinel.saved"))
    try p.setVodFeature(.seriesSubscriptions, enabled: true)
    store.syncDiscoveryConfiguration()
    #expect(store.discovery.isOn(.subscriptions) == (hook != .deliberateReadControl))
  }
}
