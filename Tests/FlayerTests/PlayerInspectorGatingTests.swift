import AppKit
import SwiftUI
import Testing
@testable import Flayer

@MainActor
struct PlayerInspectorGatingTests {
    enum Gate: CaseIterable, Sendable {
        case master, points, midroll, anime, tracks, sync, playlists
    }

    private func enabled() -> FlayerPreferences {
        var prefs = FlayerPreferences()
        prefs.vodEnabled = true
        for feature in [VodFeature.skipPoints, .midrollSkips, .anime4K] { prefs.setVodOptIn(feature, to: true) }
        for feature in [FlayerLocalFeature.seriesTracks, .subtitleSync, .smartPlaylists] { prefs.setLocalFeature(feature, to: true) }
        return prefs
    }

    @Test func newFeaturesAreNotPresentByDefault() {
        for master in [false, true] {
            var prefs = FlayerPreferences()
            prefs.vodEnabled = master
            let g = PlayerInspectorGates(prefs)
            #expect(!g.skipPoints && !g.midroll && !g.anime4K)
            #expect(!g.seriesTracks && !g.subtitleSync && !g.smartPlaylists)
        }
    }

    @Test(arguments: Gate.allCases)
    func eachSwitchRemovesItsOwnEntryPoints(_ gate: Gate) {
        var prefs = enabled()
        let on = PlayerInspectorGates(prefs)
        #expect(on.skipPoints && on.midroll && on.anime4K)
        #expect(on.seriesTracks && on.subtitleSync && on.smartPlaylists)
        disable(gate, in: &prefs)
        let now = PlayerInspectorGates(prefs)
        let master = gate != .master
        #expect(now.skipPoints == (master && gate != .points))
        #expect(now.midroll == (master && gate != .points && gate != .midroll))
        #expect(now.anime4K == (master && gate != .anime))
        #expect(now.seriesTracks == (master && gate != .tracks))
        #expect(now.subtitleSync == (master && gate != .sync))
        #expect(now.smartPlaylists == (master && gate != .playlists))
    }

    private func disable(_ gate: Gate, in prefs: inout FlayerPreferences) {
        switch gate {
        case .master: prefs.vodEnabled = false
        case .points: prefs.setVodOptIn(.skipPoints, to: false)
        case .midroll: prefs.setVodOptIn(.midrollSkips, to: false)
        case .anime: prefs.setVodOptIn(.anime4K, to: false)
        case .tracks: prefs.setLocalFeature(.seriesTracks, to: false)
        case .sync: prefs.setLocalFeature(.subtitleSync, to: false)
        case .playlists: prefs.setLocalFeature(.smartPlaylists, to: false)
        }
    }

    private func hostedEntries(in session: FlayerSession, tab: FlayerInspectorTab) -> Set<PlayerInspectorEntryPoint> {
        _ = NSApplication.shared
        session.ui.inspectorTab = tab
        let bounds = NSRect(x: 0, y: 0, width: 344, height: 1200)
        let host = NSHostingView(rootView: InspectorView(session: session)
            .environment(\.flayerProbeInspectorEntries, true)
            .frame(width: bounds.width, height: bounds.height)
            .flayerTextScaleRoot().flayerHostedRoot())
        let window = NSWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.frame = bounds
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()

        // Walk actual AppKit children. The SwiftUI AX tree is not available headlessly.
        var seen: Set<PlayerInspectorEntryPoint> = []
        func visit(_ view: NSView) {
            if let id = view.identifier, let entry = PlayerInspectorEntryPoint.allCases.first(where: { $0.probeIdentifier == id }) {
                seen.insert(entry)
            }
            view.subviews.forEach(visit)
        }
        visit(host)
        return seen
    }

    @Test(arguments: Gate.allCases)
    func hostedInspectorOmitsTheRealControlWhenItsSwitchIsOff(_ gate: Gate) throws {
        try withFixture { fixture, preferences in
            fixture.apply(.playing)
            let session = fixture.session
            let identity = VodStableIdentity(titleKey: "fixture", episodeNumber: 1, displayName: "时轨之门")  // l10n-ignore
            let source = try #require(VodURLCodec.encode(identity))
            session.ui.inspectorVisible = true
            session.ui.vodPlayback.episodeNumber = 1
            session.ui.vodPlayback.markers = .init(introEnd: 92, middle: [.init(start: 1_265, end: 1_360)])
            session.snapshotVodAnime4K = VodAnime4KRules.data(isVod: true, supportsShaders: true, globalMode: .smart, selected: .c)
            session.snapshotSeriesTrackForget = .init(persistHistory: true, active: true)
            let initialPlayer = session.controller.vodPlayer

            let midroll: Set<PlayerInspectorEntryPoint> = [.midrollRow, .midrollStart, .midrollEnd]
            let all: [(FlayerInspectorTab, Set<PlayerInspectorEntryPoint>)] = [
                (.chapters, midroll.union([.skipPoints])), (.video, [.anime4K]),
                (.subtitles, [.seriesTracks, .subtitleSync]), (.audio, [.seriesTracks]), (.playlist, [.smartPlaylists]),
            ]
            let hidden: Set<PlayerInspectorEntryPoint>
            switch gate {
            case .master: hidden = Set(PlayerInspectorEntryPoint.allCases)
            case .points: hidden = midroll.union([.skipPoints])
            case .midroll: hidden = midroll
            case .anime: hidden = [.anime4K]
            case .tracks: hidden = [.seriesTracks]
            case .sync: hidden = [.subtitleSync]
            case .playlists: hidden = [.smartPlaylists]
            }
            for (tab, present) in all where !present.isDisjoint(with: hidden) {
                session.model.media?.sourceURL = tab == .chapters ? source : fixture.playingFile
                preferences.value = enabled()
                // A missing probe or a hollow AppKit host fails here, before we assert absence.
                #expect(hostedEntries(in: session, tab: tab) == present, "\(gate), \(tab): enabled")
                var off = preferences.value
                disable(gate, in: &off)
                preferences.value = off
                #expect(hostedEntries(in: session, tab: tab) == present.subtracting(hidden), "\(gate), \(tab): disabled")
            }
            #expect(!session.hasVodLoaded && !session.hasCinemaLoaded)
            #expect(session.offlineIfLoaded == nil)
            #expect(session.controller.vodPlayer === initialPlayer)
        }
    }

    private func withFixture(_ body: (FlayerRenderFixture, FlayerPreferencesStore) throws -> Void) throws {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("inspector-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let root = try FlayerUITestEnvironment.prepareRoot(in: work)
        try FlayerUITestEnvironment.$renderRoot.withValue(root) {
            try FlayerUITestEnvironment.$renderDefaults.withValue(FlayerInMemoryDefaults()) {
                let preferences = FlayerPreferencesStore(fileURL: FlayerPreferencesStore.fileURL)
                try FlayerPreferencesStore.$scopedStore.withValue(preferences) {
                    let fixture = try FlayerRenderFixture(work: work)
                    defer { fixture.library.close() }
                    try body(fixture, preferences)
                }
            }
        }
    }

    @Test func aStaleContextMenuCannotDiscardANewDraftOrActAfterOptOut() throws {
        try withFixture { fixture, preferences in
            fixture.apply(.playing)
            let session = fixture.session
            preferences.value = enabled()
            let identity = VodStableIdentity(titleKey: "fixture", episodeNumber: 1, displayName: "时轨之门")  // l10n-ignore
            let source = try #require(VodURLCodec.encode(identity))
            session.model.media?.sourceURL = source
            session.ui.vodPlayback.midrollDraftStart = 10
            let stale = VodSkipPointsActions.live(session: session)
            session.ui.vodPlayback.midrollDraftStart = 20
            stale.discardDraft()
            #expect(session.ui.vodPlayback.midrollDraftStart == 20)
            let visible = VodSkipPointsActions.live(session: session)
            preferences.value.setVodOptIn(.midrollSkips, to: false)
            visible.discardDraft()
            #expect(session.ui.vodPlayback.midrollDraftStart == 20)
            preferences.value.setVodOptIn(.midrollSkips, to: true)
            VodSkipPointsActions.live(session: session).discardDraft()
            #expect(session.ui.vodPlayback.midrollDraftStart == nil)

            var removed: [VodSkipPointRef] = []
            var jumped: [Double] = []
            @MainActor func capture() throws -> (VodSkipPointsActions, VodSkipPointsData.Row, Double) {
                let state = session.ui.vodPlayback
                let row = try #require(VodSkipRules.data(markers: state.markers, unreadable: false, isVod: true,
                    episodeNumber: 1, draft: nil, showsMidroll: true, isPersistent: true, menu: .init()).rows.first)
                let time = try #require(row.seekTime)
                let actions = VodSkipPointsActions.live(session: session, onRemove: { removed.append($0) },
                                                       onSeek: { jumped.append($0) })
                return (actions, row, time)
            }

            session.ui.vodPlayback.itemIdentity = 1
            session.ui.vodPlayback.markers = .init(middle: [.init(start: 25, end: 40), .init(start: 90, end: 110)])
            let (oldMarkers, oldRow, oldTime) = try capture()
            session.ui.vodPlayback.markers = .init(middle: [.init(start: 90, end: 110)])
            oldMarkers.removeAction(for: oldRow)()
            oldMarkers.seek(oldTime)
            #expect(removed.isEmpty && jumped.isEmpty, "an old index and jump cannot be used against edited marks")

            let (oldItem, replayRow, replayTime) = try capture()
            // Replay the same source with the same marks under a new playback identity.
            session.ui.vodPlayback.itemIdentity = 2
            oldItem.removeAction(for: replayRow)()
            oldItem.seek(replayTime)
            #expect(removed.isEmpty && jumped.isEmpty, "a prior playback item cannot remove or seek")

            let (beforeOptOut, activeRow, activeTime) = try capture()
            preferences.value.setVodOptIn(.skipPoints, to: false)
            beforeOptOut.removeAction(for: activeRow)()
            beforeOptOut.seek(activeTime)
            #expect(removed.isEmpty && jumped.isEmpty, "neither menu action can run after opt-out")

            preferences.value.setVodOptIn(.skipPoints, to: true)
            let (current, currentRow, currentTime) = try capture()
            current.removeAction(for: currentRow)()
            current.seek(currentTime)
            #expect(removed == [.middle(0)])
            #expect(jumped == [110])
            #expect(session.ui.osd == nil)
            #expect(!session.hasVodLoaded)
        }
    }

    @Test func everyInspectorPictureLaysOutWithoutStartingServicesAndResets() throws {
        try withFixture { fixture, _ in
            let session = fixture.session
            let initialPlayer = session.controller.vodPlayer
            let surfaces = FlayerRenderSurfaces.vodInspector
            let audioReviewSurface = "inspector-audio-series-tracks-history-off"
            #expect(surfaces.filter { $0.name != audioReviewSurface }.count == 13)
            #expect(surfaces.count == 14)
            #expect(surfaces.map(\.name) == FlayerRenderExpected.vodInspector)
            for surface in surfaces {
                let name = surface.name
                let env = FlayerRenderEnv(fixture: fixture, options: FlayerRenderOptions(), appearance: .light, frame: .bright, size: surface.size)
                let built = try surface.build(env)
                built.view.frame = NSRect(origin: .zero, size: built.size ?? surface.size)
                built.view.layoutSubtreeIfNeeded()
                #expect(session.ui.inspectorVisible, "\(name)")
                #expect((session.snapshotVodSkipPoints != nil) == name.hasPrefix("inspector-vod-skip-points"), "\(name)")
                #expect((session.snapshotVodAnime4K != nil) == name.hasPrefix("inspector-video-vod-anime4k"), "\(name)")
                #expect((session.snapshotSeriesTrackForget != nil) == (name.hasPrefix("inspector-subtitles-vod-tools") || name == audioReviewSurface), "\(name)")
                if name == audioReviewSurface {
                    #expect(session.ui.inspectorTab == .audio)
                    #expect(session.snapshotSeriesTrackForget?.enabled == false)
                }
                #expect(!session.hasVodLoaded && !session.hasCinemaLoaded, "\(name)")
                #expect(session.offlineIfLoaded == nil, "\(name)")
                #expect(session.controller.vodPlayer === initialPlayer, "\(name)")
                fixture.reset()
                #expect(session.snapshotVodSkipPoints == nil && session.snapshotVodAnime4K == nil && session.snapshotSeriesTrackForget == nil)
                #expect(PlayerInspectorGates(session: session) == PlayerInspectorGates(FlayerPreferences()))
            }
        }
    }
}
