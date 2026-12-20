import AVFoundation
import Foundation

extension PlaybackCoordinator {
  func resetSeriesTracks() {
    seriesContext?.invalidate()
    seriesContext = nil
    seriesOpenHistoryRevision = library.historyRevision
    seriesManualKinds.removeAll()
    seriesGlobalAudioFence.cancel()
    seriesGlobalAudioFence = MPVPropertyTransactionFence()
  }
  func liveSeriesContext() -> SeriesTrackContext? {
    guard configuration.rememberSeriesTracks, configuration.persistHistory, item.stage == .ready,
      seriesOpenHistoryRevision == library.historyRevision, let url = originalSource?.url,
      let database = library.database
    else { return nil }
    if let c = seriesContext, c.generation == generation, c.history == library.historyRevision {
      return c.key == nil ? nil : c
    }
    let c = SeriesTrackContext(generation: generation, history: library.historyRevision)
    c.key = seriesRegisteredKeys[url] ?? SeriesTrackKey.resolve(url, library: library)
    seriesContext = c
    if let k = c.key {
      c.choices = (try? SeriesTrackStore.choices(for: k, database: database)) ?? [:]
      for kind in seriesManualKinds { c.hold(kind) }
    }
    return c.key == nil ? nil : c
  }
  func currentSeriesScope(_ c: SeriesTrackContext) -> Bool {
    seriesContext === c && generation == c.generation && configuration.rememberSeriesTracks
      && configuration.persistHistory && item.stage == .ready
      && library.historyRevision == c.history
  }
  /// The user's deliberate pick controls this kind for the rest of this generation, even if its language is unknown.
  func holdSeriesTrack(_ kind: FlayerTrackKind) {
    seriesManualKinds.insert(kind)
    if kind == .audio { seriesGlobalAudioFence.cancel() }
    liveSeriesContext()?.hold(kind)
  }
  func persistSeriesPick(
    _ choice: SeriesTrackChoice?, kind: FlayerTrackKind, context c: SeriesTrackContext
  ) {
    guard currentSeriesScope(c), let key = c.key, let db = library.database else { return }
    do {
      try SeriesTrackStore.save(choice, kind: kind, key: key, database: db)
      c.choices[kind] = choice
    } catch { return }  // Playback is authoritative; a preference-store failure never interrupts it.
  }
  @discardableResult
  public func forgetCurrentSeriesTracks() -> Bool {
    guard let c = liveSeriesContext(), let key = c.key, let db = library.database else {
      return false
    }
    do {
      try db.transaction {
        for k in [FlayerTrackKind.audio, .subtitle] {
          try SeriesTrackStore.save(nil, kind: k, key: key, database: db)
        }
      }
      c.invalidate()
      c.choices.removeAll()
      c.touched.formUnion([.audio, .subtitle])
      return true
    } catch { return false }
  }

  func seriesTrackRestoreNeeded(_ c: SeriesTrackContext) -> Bool {
    c.choices.keys.contains {
      !c.touched.contains($0) && !c.used.contains($0) && c.pending[$0] == nil
    }
  }
  func maybeRestoreMPVSeriesTracks(_ core: MPVBackend, native: UInt64, tracks: [MPVTrack]) {
    guard let c = liveSeriesContext(), seriesTrackRestoreNeeded(c), c.lastMPV != tracks else {
      return
    }
    c.lastMPV = tracks
    planSeriesTracks(c, tracks: tracks.compactMap(SeriesTrackCandidate.init)) {
      [weak self] kind, id, choice in
      let fence = MPVPropertyTransactionFence()
      c.pending[kind] = fence
      Task { @MainActor [weak self] in
        guard let self, self.currentSeriesScope(c), !fence.isCancelled else { return }
        defer { if c.pending[kind] === fence { c.pending[kind] = nil } }
        do {
          _ = try await core.selectSeriesFileTrack(
            kind, id: id, expected: native, fence: fence, restore: choice)
          guard self.currentSeriesScope(c), !fence.isCancelled else { return }
          c.used.insert(kind)
        } catch {
          // New tracks may have arrived between the snapshot and the actor write. Try once on the fresh inventory;
          // never spin when the decoder rejects an unchanged list.
          if let latest = try? await core.currentTrackList(), self.currentSeriesScope(c),
            !fence.isCancelled,
            c.pending[kind] === fence, latest != tracks
          {
            c.pending[kind] = nil
            c.lastMPV = nil
            self.maybeRestoreMPVSeriesTracks(core, native: native, tracks: latest)
          }
        }
      }
    }
  }
  private func planSeriesTracks(
    _ c: SeriesTrackContext, tracks: [SeriesTrackCandidate],
    apply: (FlayerTrackKind, FlayerTrackID?, SeriesTrackChoice) -> Void
  ) {
    for kind in [FlayerTrackKind.audio, .subtitle] {
      guard let choice = c.choices[kind], !c.touched.contains(kind), !c.used.contains(kind),
        c.pending[kind] == nil
      else { continue }
      switch choice {
      case .off: apply(kind, nil, choice)
      case .match(let signature):
        if let id = SeriesTrackCandidate.uniqueMatch(signature, kind: kind, in: tracks) {
          apply(kind, id, choice)
        }
      }
    }
  }
  func avSeriesTracks(_ item: AVPlayerItem) -> [SeriesTrackCandidate] {
    var tracks: [SeriesTrackCandidate] = []
    for (kind, ch) in [
      (FlayerTrackKind.audio, AVMediaCharacteristic.audible), (.subtitle, .legible),
    ] {
      guard let group = item.asset.mediaSelectionGroup(forMediaCharacteristic: ch) else { continue }
      for (i, o) in group.options.enumerated() {
        let s = SeriesTrackSignature(
          language: o.extendedLanguageTag ?? o.locale?.identifier ?? "", title: o.displayName,
          forced: o.hasMediaCharacteristic(.containsOnlyForcedSubtitles),
          hearing: o.hasMediaCharacteristic(.transcribesSpokenDialogForAccessibility),
          described: o.hasMediaCharacteristic(.describesVideoForAccessibility), kind: kind)
        tracks.append(.init(.init(kind: kind, raw: String(i)), s))
      }
    }
    return tracks
  }
  func maybeRestoreAVSeriesTracks() {
    guard let c = liveSeriesContext(), seriesTrackRestoreNeeded(c),
      let item = avEngine.player.currentItem
    else { return }
    let tracks = avSeriesTracks(item)
    guard tracks != c.lastAV else { return }
    c.lastAV = tracks
    planSeriesTracks(c, tracks: tracks) { kind, id, _ in
      let characteristic: AVMediaCharacteristic = kind == .audio ? .audible : .legible
      guard let g = item.asset.mediaSelectionGroup(forMediaCharacteristic: characteristic) else {
        return
      }
      if let id, let i = Int(id.raw), g.options.indices.contains(i) {
        item.select(g.options[i], in: g)
      } else if id == nil && g.allowsEmptySelection {
        item.select(nil, in: g)
      } else {
        return
      }
      c.used.insert(kind)
    }
  }
}
