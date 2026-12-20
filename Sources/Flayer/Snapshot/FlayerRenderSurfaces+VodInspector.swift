import AppKit

/// Fixed inspector rows only. No source is registered and the pictures never ask a playback service for their data.
private enum VodInspectorPicture: String, CaseIterable {
    case points = "inspector-vod-skip-points"
    case empty = "inspector-vod-skip-points-empty"
    case draft = "inspector-vod-skip-points-draft"
    case volatile = "inspector-vod-skip-points-volatile"
    case unreadable = "inspector-vod-skip-points-unreadable"
    case notVod = "inspector-vod-skip-points-not-vod"
    case film = "inspector-vod-skip-points-film"
    case anime = "inspector-video-vod-anime4k"
    case blocked = "inspector-video-vod-anime4k-blocked"
    case subtitle = "inspector-subtitles-vod-tools"
    case historyOff = "inspector-subtitles-vod-tools-history-off"
    case audioHistoryOff = "inspector-audio-series-tracks-history-off"
    case playlist = "inspector-playlist-smart"
    case onlyB = "inspector-chapters-ab-only-b"

    var tab: FlayerInspectorTab {
        switch self {
        case .anime, .blocked: return .video
        case .subtitle, .historyOff: return .subtitles
        case .audioHistoryOff: return .audio
        case .playlist: return .playlist
        default: return .chapters
        }
    }

    @MainActor func makeSurface() -> FlayerRenderSurface {
        .init(name: rawValue, group: "inspector", size: CGSize(width: 1180, height: 720), usesWindowSize: true, overVideo: true) { env in
            var built = FlayerRenderSurfaces.mainStage(env, .playing, recents: true) { session in
                configure(session, fixture: env.fixture)
            }
            if tab == .video {
                built.notes.append("Closed menu only. The system menu and its disabled items are not drawn by the renderer.")
            }
            return built
        }
    }

    @MainActor private func configure(_ session: FlayerSession, fixture: FlayerRenderFixture) {
        session.ui.inspectorVisible = true
        session.ui.inspectorTab = tab
        let title = self == .film ? "雾港的回声" : "时轨之门"  // l10n-ignore
        session.model.media?.title = title
        session.controller.item.begin(generation: 1)
        session.controller.item.known(title: title, kind: .localFile)
        session.controller.item.setStage(.ready)
        let store = session.attachedPreferences ?? FlayerPreferencesStore.shared
        var preferences = store.value
        preferences.vodEnabled = true
        switch self {
        case .anime, .blocked:
            preferences.setVodOptIn(.anime4K, to: true)
            preferences.pictureEffects.mode = self == .blocked ? .off : .smart
            session.snapshotVodAnime4K = VodAnime4KRules.data(isVod: true, supportsShaders: true,
                globalMode: preferences.pictureEffects.mode, selected: self == .blocked ? nil : .c)
        case .subtitle, .historyOff:
            preferences.setLocalFeature(.seriesTracks, to: true)
            preferences.setLocalFeature(.subtitleSync, to: true)
            session.snapshotSeriesTrackForget = SeriesTrackForgetState(persistHistory: self != .historyOff, active: true)
            let primary = session.model.selectedTracks[.subtitle]
            session.model.tracks.removeAll { $0.id.kind == .subtitle && $0.id != primary }
        case .audioHistoryOff:
            preferences.setLocalFeature(.seriesTracks, to: true)
            session.snapshotSeriesTrackForget = SeriesTrackForgetState(persistHistory: false, active: true)
        case .playlist:
            preferences.setLocalFeature(.smartPlaylists, to: true)
            // Use the harness's restorable single-item mode, with an invented filename for this surface.
            fixture.useSingleItemPlaylist()
            let url = fixture.work.appendingPathComponent(title + ".mkv")
            fixture.playlist.load(sources: [MediaSource(url: url, kind: .file)])
        case .onlyB:
            session.model.abLoop = .init(end: 1_000)
        default:
            preferences.setVodOptIn(.skipPoints, to: true)
            preferences.setVodOptIn(.midrollSkips, to: true)
            session.snapshotVodSkipPoints = .init(data: skipData())
        }
        if tab == .chapters {
            session.model.chapters = []
            session.model.currentChapterIndex = nil
            session.model.bookmarks = []
        }
        store.value = preferences
    }

    private func skipData() -> VodSkipPointsData {
        let isVod = self != .notVod
        let ready = isVod && self != .unreadable
        let hasPoints = ready && self != .empty && self != .draft
        let middle: [VodMarkerInterval] = self == .points
            ? [.init(start: 1_265, end: 1_360), .init(start: 1_800, end: 1_845)] : []
        let markers = hasPoints ? VodSkipPoints(introEnd: 92, outroStart: 2_530, middle: middle) : VodSkipPoints()
        let menu = VodSkipMenuState(isPresent: isVod, showsMidroll: true, canMark: ready, canEndMidroll: self == .draft,
                                    hasPoints: hasPoints, isFilm: self == .film)
        return VodSkipRules.data(markers: markers, unreadable: self == .unreadable, isVod: isVod, episodeNumber: self == .film ? 0 : 1,
                                 draft: self == .draft ? 1_265 : nil, showsMidroll: true, isPersistent: self != .volatile, menu: menu)
    }
}

extension FlayerRenderSurfaces {
    static let vodInspector: [FlayerRenderSurface] = VodInspectorPicture.allCases.map { $0.makeSurface() }

    static func resetVodInspector(_ session: FlayerSession) {
        session.snapshotVodSkipPoints = nil
        session.snapshotVodAnime4K = nil
        session.snapshotSeriesTrackForget = nil
    }
}
