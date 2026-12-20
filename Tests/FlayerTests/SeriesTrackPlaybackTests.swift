import Foundation
import Testing

@testable import Flayer

@Suite(.serialized) @MainActor struct SeriesTrackPlaybackTests {
  private func encode(_ file: URL, _ scratch: URL, audio: [String], subs: [String]) async throws {
    let sub = scratch.appendingPathComponent("fixture-cues.srt")
    try Data("1\n00:00:00,100 --> 00:00:01,000\nfixture\n".utf8).write(to: sub)
    let tool = try #require(BackendToolLocator.executable("ffmpeg"))
    var args = [
      "-nostdin", "-loglevel", "error", "-f", "lavfi", "-i", "color=c=black:s=96x64:r=5:d=3",
      "-f", "lavfi", "-i", "anullsrc=d=3:r=16000", "-i", sub.path, "-map", "0:v",
    ]
    for _ in audio { args += ["-map", "1:a"] }
    for _ in subs { args += ["-map", "2:s"] }
    args += ["-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac", "-c:s", "srt"]
    for (i, lang) in audio.enumerated() {
      args += [
        "-metadata:s:a:\(i)", "language=\(lang)", "-disposition:a:\(i)", i == 0 ? "default" : "0",
      ]
    }
    for (i, title) in subs.enumerated() {
      args += [
        "-metadata:s:s:\(i)", "language=zho", "-metadata:s:s:\(i)", "title=\(title)",
        "-disposition:s:\(i)", i == 0 ? "default" : "0",
      ]
    }
    let run = try await BackendProcess.run(executable: tool, arguments: args + [file.path])
    try #require(run.status == 0)
  }
  private func wait(_ c: PlaybackCoordinator, _ predicate: ([MPVTrack]) -> Bool) async -> Bool {
    for _ in 0..<80 {
      if let m = c.mpv, let tracks = try? await m.currentTrackList(), predicate(tracks) {
        return true
      }
      try? await Task.sleep(nanoseconds: 25_000_000)
    }
    return false
  }
  @Test func actualCoordinatorRestoresLanguageAndScriptAfterRenumberingButNotForAnotherShow()
    async throws
  {
    let dir = try ArtworkTestSupport.scratchFolder("series-tracks")
    defer { try? FileManager.default.removeItem(at: dir) }
    let a = dir.appendingPathComponent("Copper Sky S01E01.mkv")
    let b = dir.appendingPathComponent("Copper Sky S01E02.mkv")
    let cFile = dir.appendingPathComponent("Purple Lake S01E01.mkv")
    try await encode(a, dir, audio: ["eng", "jpn", "fra"], subs: ["Traditional", "Simplified"])
    try await encode(
      b, dir, audio: ["eng", "fra", "jpn"], subs: ["Traditional", "Forced", "Simplified"])
    try FileManager.default.copyItem(at: b, to: cFile)
    let lib = MediaLibrary(databaseURL: dir.appendingPathComponent("library.db"))
    let c = PlaybackCoordinator(
      configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: true),
      playlist: PlaylistStore(fileURL: dir.appendingPathComponent("queue.json")), library: lib)
    let session = FlayerSession(controller: c)
    let prefs = FlayerPreferencesStore(fileURL: dir.appendingPathComponent("prefs.json"))
    prefs.value = try JSONDecoder().decode(
      FlayerPreferences.self,
      from: Data(
        #"{"vodEnabled":true,"rememberSeriesTracks":true,"persistHistory":true,"similarFiles":"selected","onlinePosterMatching":false,"autoReuseTranscripts":false}"#
          .utf8))
    prefs.attach(to: session)
    do {
      func open(_ url: URL) async throws {
        try await c.open(
          .init(source: .url(url), autoplay: false, startTime: 0, enginePreference: .mpv))
      }
      try await open(a)
      let m = try #require(c.mpv)
      let tracks = try await m.currentTrackList()
      let ja = try #require(tracks.first { $0.kind == "audio" && $0.language == "jpn" })
      let hans = try #require(tracks.first { $0.kind == "sub" && $0.title == "Simplified" })
      c.select(track: .init(kind: .audio, raw: String(ja.id)), kind: .audio)
      c.select(track: .init(kind: .subtitle, raw: String(hans.id)), kind: .subtitle)
      func matches(_ tracks: [MPVTrack], _ audio: String, _ sub: String?) -> Bool {
        tracks.contains { $0.kind == "audio" && $0.selected && $0.language == audio }
          && tracks.first { $0.kind == "sub" && $0.selected }?.title == sub
      }
      try #require(await wait(c) { matches($0, "jpn", "Simplified") })
      let retiredGeneration = c.generation
      try await open(b)
      #expect(
        !c.select(
          track: .init(kind: .subtitle, raw: String(hans.id)), kind: .subtitle,
          forGeneration: retiredGeneration))
      #expect(await wait(c) { matches($0, "jpn", "Simplified") })
      c.select(track: nil, kind: .subtitle)
      try #require(await wait(c) { !$0.contains { $0.kind == "sub" && $0.selected } })
      try await open(a)
      #expect(await wait(c) { matches($0, "jpn", nil) })
      try await open(cFile)
      #expect(await wait(c) { matches($0, "eng", "Traditional") })
    } catch {
      await c.shutdown()
      lib.close()
      throw error
    }
    await c.shutdown()
    lib.close()
  }

  @Test
  func lateDiscoveredTrackCanSatisfyAPreferenceButCannotUndoManualChoiceOrPersistInPrivateMode()
    async throws
  {
    let dir = try ArtworkTestSupport.scratchFolder("series-late")
    defer { try? FileManager.default.removeItem(at: dir) }
    let a = dir.appendingPathComponent("Azure Moon S01E01.mkv")
    let b = dir.appendingPathComponent("Azure Moon S01E02.mkv")
    try await encode(a, dir, audio: ["eng", "jpn"], subs: ["Traditional", "Simplified"])
    try await encode(b, dir, audio: ["eng", "jpn"], subs: ["Traditional"])
    let lib = MediaLibrary(databaseURL: dir.appendingPathComponent("lib.db"))
    var cfg = PlaybackCoordinatorConfiguration(
      softwareRendering: true, audioEnabled: false, persistHistory: true)
    cfg.rememberSeriesTracks = true
    cfg.similarFiles = .selected
    let c = PlaybackCoordinator(
      configuration: cfg, playlist: .init(fileURL: dir.appendingPathComponent("q.json")),
      library: lib)
    do {
      func open(_ file: URL) async throws {
        try await c.open(
          .init(source: .url(file), autoplay: false, startTime: 0, enginePreference: .mpv))
      }
      try await open(a)
      let mpv = try #require(c.mpv)
      let hans = try #require(try await mpv.currentTrackList().first { $0.title == "Simplified" })
      c.select(track: .init(kind: .subtitle, raw: String(hans.id)), kind: .subtitle)
      try #require(
        await wait(c) {
          $0.contains { $0.kind == "sub" && $0.selected && $0.title == "Simplified" }
        })
      try await open(b)
      #expect(
        await wait(c) {
          $0.contains { $0.kind == "sub" && $0.selected && $0.title == "Traditional" }
        })
      func add(_ stem: String) async throws {
        let url = dir.appendingPathComponent(stem + ".srt")
        try Data("1\n00:00:00,100 --> 00:00:01,000\nfixture\n".utf8).write(to: url)
        _ = try await mpv.loadSubtitle(
          url: url, select: false, language: "zh-Hans",
          expectedGeneration: await mpv.playbackSnapshot().generation)
      }
      try await add("arbitrary-fixture-a")
      #expect(await wait(c) { $0.contains { $0.kind == "sub" && $0.selected && $0.external } })
      try await open(b)
      let native = try #require(
        try await mpv.currentTrackList().first { $0.kind == "sub" && $0.title == "Traditional" })
      c.select(track: .init(kind: .subtitle, raw: String(native.id)), kind: .subtitle)
      try await add("arbitrary-fixture-b")
      try await Task.sleep(nanoseconds: 250_000_000)
      #expect(
        try await mpv.currentTrackList().contains {
          $0.kind == "sub" && $0.selected && $0.title == "Traditional"
        })
      c.configuration.persistHistory = false
      c.select(track: nil, kind: .subtitle)
      try #require(await wait(c) { !$0.contains { $0.kind == "sub" && $0.selected } })
      let key = try #require(SeriesTrackKey.resolve(a, library: lib))
      let db = try #require(lib.database)
      #expect(
        try SeriesTrackStore.choices(for: key, database: db)[.subtitle]
          == .match(
            try #require(
              SeriesTrackSignature(language: "zho", title: "Traditional", kind: .subtitle))))
      c.configuration.persistHistory = true
      try await open(a)
      #expect(
        await wait(c) {
          $0.contains { $0.kind == "sub" && $0.selected && $0.title == "Traditional" }
        })
    } catch {
      await c.shutdown()
      lib.close()
      throw error
    }
    await c.shutdown()
    lib.close()
  }

  @Test func actualAVFoundationSelectionGroupRestoresAudioOnNextEpisode() async throws {
    let dir = try ArtworkTestSupport.scratchFolder("series-av")
    defer { try? FileManager.default.removeItem(at: dir) }
    let a = dir.appendingPathComponent("Green River S01E01.mp4")
    let b = dir.appendingPathComponent("Green River S01E02.mp4")
    let tool = try #require(BackendToolLocator.executable("ffmpeg"))
    func asset(_ out: URL, _ langs: [String]) async throws {
      var args = [
        "-nostdin", "-v", "error", "-f", "lavfi", "-i", "color=s=96x64:r=6:d=2", "-f", "lavfi",
        "-i", "anullsrc=r=22050:d=2", "-map", "0:v",
      ]
      for _ in langs { args += ["-map", "1:a"] }
      args += [
        "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac",
        "-movflags", "+faststart",
      ]
      for (i, lang) in langs.enumerated() {
        args += [
          "-metadata:s:a:\(i)", "language=\(lang)", "-disposition:a:\(i)", i == 0 ? "default" : "0",
        ]
      }
      let r = try await BackendProcess.run(executable: tool, arguments: args + [out.path])
      try #require(r.status == 0)
    }
    try await asset(a, ["eng", "jpn"])
    try await asset(b, ["eng", "fra", "jpn"])
    let lib = MediaLibrary(databaseURL: dir.appendingPathComponent("lib.db"))
    var cfg = PlaybackCoordinatorConfiguration(
      softwareRendering: true, audioEnabled: false, persistHistory: true)
    cfg.rememberSeriesTracks = true
    cfg.similarFiles = .selected
    let c = PlaybackCoordinator(
      configuration: cfg, playlist: .init(fileURL: dir.appendingPathComponent("q.json")),
      library: lib)
    do {
      func open(_ url: URL) async throws {
        try await c.open(
          .init(source: .url(url), autoplay: false, startTime: 0, enginePreference: .avfoundation))
      }
      try await open(a)
      let group = try #require(
        c.avEngine.player.currentItem?.asset.mediaSelectionGroup(forMediaCharacteristic: .audible))
      func japanese(_ s: String?) -> Bool { s?.lowercased() == "ja" || s?.lowercased() == "jpn" }
      let idx = try #require(
        group.options.firstIndex { japanese($0.extendedLanguageTag ?? $0.locale?.identifier) })
      c.select(track: .init(kind: .audio, raw: String(idx)), kind: .audio)
      func selected() -> Bool {
        guard let item = c.avEngine.player.currentItem,
          let g = item.asset.mediaSelectionGroup(forMediaCharacteristic: .audible),
          let o = item.currentMediaSelection.selectedMediaOption(in: g)
        else { return false }
        return japanese(o.extendedLanguageTag ?? o.locale?.identifier)
      }
      for _ in 0..<40 where !selected() { try await Task.sleep(nanoseconds: 25_000_000) }
      try #require(selected())
      try await open(b)
      for _ in 0..<40 where !selected() { try await Task.sleep(nanoseconds: 25_000_000) }
      #expect(c.model.engine == .avfoundation && selected())
    } catch {
      await c.shutdown()
      lib.close()
      throw error
    }
    await c.shutdown()
    lib.close()
  }

  @Test func actualVodRegistryRestoresAcrossTwoSyntheticEpisodeStreams() async throws {
    let dir = try ArtworkTestSupport.scratchFolder("series-vod-tracks")
    defer { try? FileManager.default.removeItem(at: dir) }
    let one = dir.appendingPathComponent("one.mkv")
    let two = dir.appendingPathComponent("two.mkv")
    try await encode(one, dir, audio: ["eng", "jpn"], subs: ["Traditional", "Simplified"])
    try await encode(
      two, dir, audio: ["eng", "fra", "jpn"], subs: ["Traditional", "Forced", "Simplified"])
    let bytes1 = try Data(contentsOf: one)
    let bytes2 = try Data(contentsOf: two)
    let server = try LoopbackHTTPServer { req in
      switch req.path {
      case "/one.mkv": return .init(headers: ["Content-Type": "video/x-matroska"], body: bytes1)
      case "/two.mkv": return .init(headers: ["Content-Type": "video/x-matroska"], body: bytes2)
      case "/api.php/provide/vod/":
        let host = req.header("host") ?? "127.0.0.1"
        return .json([
          "code": 1, "page": 1, "pagecount": 1, "limit": 1, "total": 1,
          "list": [
            [
              "vod_id": "1", "vod_name": "Generated Fixture", "vod_year": "2025",
              "vod_play_from": "fixture",
              "vod_play_url": "E1$http://\(host)/one.mkv#E2$http://\(host)/two.mkv",
            ]
          ],
        ])
      default: return .init(status: 404)
      }
    }
    let origin = try await server.start()
    defer { server.stop() }
    let source = VodSource(name: "owned-fixture", baseURL: origin)
    let regs = RemoteDriveRegistry()
    let lib = MediaLibrary(databaseURL: dir.appendingPathComponent("lib.sqlite"), drives: regs)
    var cfg = PlaybackCoordinatorConfiguration(
      softwareRendering: true, audioEnabled: false, persistHistory: true)
    cfg.rememberSeriesTracks = true
    let c = PlaybackCoordinator(
      configuration: cfg,
      playlist: PlaylistStore(fileURL: dir.appendingPathComponent("queue.json")), library: lib)
    c.drives = regs
    c.systemProxyApplies = { _ in false }
    let prefs = FlayerPreferencesStore(fileURL: dir.appendingPathComponent("prefs.json"))
    prefs.value.vodEnabled = true
    prefs.value.vodSources = [source]
    let session = FlayerSession(controller: c)
    session.attachedPreferences = prefs
    session.vod.register(in: regs)
    let title = VodTitle(
      id: "fixture", titleKey: "this-fixture", title: "Generated Fixture", year: 2025, season: 1,
      offers: [
        .init(
          source: source, vodID: "1", title: "Generated Fixture",
          lines: [
            .init(
              index: 0, name: "fixture",
              episodes: [
                .init(
                  number: 1, label: "First", streamURL: origin.appendingPathComponent("one.mkv")),
                .init(
                  number: 2, label: "Second", streamURL: origin.appendingPathComponent("two.mkv")),
              ])
          ], detailLoaded: true)
      ])
    do {
      func open(_ ep: Int) async throws {
        let src = try #require(session.vod.playbackSource(for: title, episode: ep))
        try await c.open(
          .init(source: .url(src.url), autoplay: false, startTime: 0, enginePreference: .mpv))
      }
      try await open(1)
      let core = try #require(c.mpv)
      let ja = try #require(
        try await core.currentTrackList().first { $0.kind == "audio" && $0.language == "jpn" })
      c.select(track: .init(kind: .audio, raw: String(ja.id)), kind: .audio)
      try #require(
        await wait(c) { $0.contains { $0.kind == "audio" && $0.language == "jpn" && $0.selected } })
      try await open(2)
      #expect(
        await wait(c) {
          $0.contains {
            $0.kind == "audio" && $0.language == "jpn" && $0.selected && $0.id != ja.id
          }
        })
      #expect(
        server.requests.contains { $0.path == "/one.mkv" }
          && server.requests.contains { $0.path == "/two.mkv" })
    } catch {
      await c.shutdown()
      lib.close()
      throw error
    }
    await c.shutdown()
    lib.close()
  }

}
