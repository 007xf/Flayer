import Foundation
import Testing

@testable import Flayer

@Suite @MainActor struct SeriesTrackMemoryTests {
  func sig(_ lang: String, _ label: String = "", _ kind: FlayerTrackKind = .subtitle)
    -> SeriesTrackSignature?
  {
    .init(language: lang, title: label, kind: kind)
  }
  @Test func tagsAreNotArbitraryMetadataAndScriptsNeverCross() throws {
    #expect(sig("jpn", "", .audio) == sig("ja", "", .audio))
    #expect(sig("chs") == sig("zho", "Simplified"))
    #expect(sig("zh_TW") == sig("chi", "Traditional"))
    #expect(sig("zh_Hant") != sig("zh-Hans"))
    #expect(sig("zh") != sig("zh-Hans"))
    #expect(sig("zh-Hant", "Simplified") == nil)
    #expect(sig("en-us") != sig("en-gb"))
    #expect(sig("und") == nil && sig("https://localhost/private") == nil && sig("") == nil)
    #expect(sig("en", "Forced") != sig("en", "Full"))
    #expect(sig("eng", "SDH") != sig("en", "Full"))
    #expect(sig("eng", "commentary", .audio) != sig("en", "", .audio))
    #expect(sig("eng", "dub", .audio) != sig("en", "original", .audio))
    #expect(sig("zh", "Cantonese", .audio) != sig("zh", "", .audio))
  }
  @Test func ambiguousMatchesLeaveTheExistingChoiceAlone() throws {
    let desired = try #require(sig("eng"))
    let one = FlayerTrackID(kind: .subtitle, raw: "1")
    let two = FlayerTrackID(kind: .subtitle, raw: "17")
    #expect(
      SeriesTrackCandidate.uniqueMatch(
        desired, kind: .subtitle, in: [.init(one, sig("eng", "SDH"))]) == nil)
    #expect(
      SeriesTrackCandidate.uniqueMatch(
        desired, kind: .subtitle, in: [.init(one, desired), .init(two, desired)]) == nil)
    #expect(
      SeriesTrackCandidate.uniqueMatch(
        desired, kind: .subtitle, in: [.init(one, sig("en", "forced")), .init(two, desired)]) == two
    )
  }
  @Test func showKeysAreScopedAndNoPrivateTitleIDOrURLAppearsInPayload() throws {
    let dir = try ArtworkTestSupport.scratchFolder("series-profile")
    defer { try? FileManager.default.removeItem(at: dir) }
    let lib = MediaLibrary(databaseURL: dir.appendingPathComponent("library.db"))
    defer { lib.close() }
    func key(_ path: String) -> SeriesTrackKey? {
      SeriesTrackKey.resolve(dir.appendingPathComponent(path), library: lib)
    }
    let a = try #require(key("one/Copper Sky/Season 1/Copper Sky S01E01.mkv"))
    #expect(a == key("one/Copper Sky/Season 2/Copper Sky S02E13.mkv"))
    #expect(a != key("two/Copper Sky/Season 1/Copper Sky S01E02.mkv"))
    #expect(a != key("one/Copper Sky/Season 1/Other Show S01E02.mkv"))
    #expect(key("some movie (2023).mp4") == nil)
    #expect(
      SeriesTrackKey.resolve(
        URL(string: "https://example.invalid/show.S01E02.mp4?token=private")!, library: lib) == nil)
    let vod = try #require(
      VodURLCodec.encode(.init(titleKey: "coppersky", episodeNumber: 4, displayName: "fixture")))
    let k = try #require(SeriesTrackKey.resolve(vod, library: lib))
    #expect(k != a)
    let db = try #require(lib.database)
    let s = try #require(sig("jpn", "sensitive note", .audio))
    try SeriesTrackStore.save(.match(s), kind: .audio, key: a, database: db)
    try SeriesTrackStore.save(.off, kind: .subtitle, key: a, database: db)
    try SeriesTrackStore.save(.off, kind: .audio, key: k, database: db)
    let other = try SQLiteDatabase(path: lib.databaseURL.path)
    #expect(
      try SeriesTrackStore.choices(for: a, database: other) == [.audio: .match(s), .subtitle: .off])
    #expect(try SeriesTrackStore.choices(for: k, database: other) == [.audio: .off])
    for row in try other.query("SELECT show_key,body FROM playback_series_tracks") {
      let bucket = try #require(row["show_key"]?.stringValue)
      #expect(bucket.count == 64)
      let body = try #require(row["body"]?.dataValue.flatMap { String(data: $0, encoding: .utf8) })
      #expect(
        !body.contains("sensitive") && !body.contains("Copper") && !body.contains("private")
          && !body.contains("raw"))
    }
    #expect(lib.clearHistory().didCommit)
    #expect(try SeriesTrackStore.choices(for: a, database: other).isEmpty)
    #expect(try SeriesTrackStore.choices(for: k, database: other).isEmpty)
  }
  @Test func serverMediaIdentityRequiresAnEpisodeAndValidOpaqueSeriesID() throws {
    func ref(_ type: String, _ id: String) throws -> MediaServerItemRef {
      let d = try JSONSerialization.data(withJSONObject: [
        "Id": "episode1", "Name": "title", "Type": type, "SeriesId": id,
      ])
      return try .init(JSONDecoder().decode(MediaServerItem.self, from: d))
    }
    #expect(try ref("Episode", "s42").seriesID == "s42")
    #expect(try ref("Movie", "s42").seriesID == nil)
    #expect(try ref("Episode", "https://example.invalid/unsafe?x").seriesID == nil)
    #expect(
      SeriesTrackKey("media-server-v1", ["acct1", "series2"])
        != SeriesTrackKey("media-server-v1", ["acct2", "series2"]))
  }
  @Test func legacySettingsStayOffAndOptInRoundTrips() throws {
    #expect(
      try !JSONDecoder().decode(FlayerPreferences.self, from: Data("{}".utf8)).rememberSeriesTracks)
    var p = FlayerPreferences()
    p.rememberSeriesTracks = true
    #expect(
      try JSONDecoder().decode(FlayerPreferences.self, from: JSONEncoder().encode(p))
        .rememberSeriesTracks)
  }
}
