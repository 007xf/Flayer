import Foundation
import Testing
@testable import Flayer

@Suite("Local features: keys, switches, side effects")
@MainActor struct FlayerLocalFeatureTests {
    private static let keys = ["cinemaEnabled", "fileOrganizerEnabled", "subtitleSyncEnabled", "smartPlaylistsEnabled",
                               "offlinePrefetchEnabled", "episodePatternsEnabled"]

    private func makeSession() throws -> (FlayerSession, FlayerPreferencesStore, URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-localfeature-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: true),
                                    playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
                                    library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        let session = FlayerSession(controller: c)
        let prefs = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("preferences.json"))
        prefs.attach(to: session)
        return (session, prefs, folder)
    }

    @Test func everyKeyIsOffByDefaultAndAMissingKeyDecodesAsOff() throws {
        let d = FlayerPreferences()
        for f in FlayerLocalFeature.allCases { #expect(!d.isLocalFeatureOn(f)) }
        let decoded = try JSONDecoder().decode(FlayerPreferences.self, from: Data(#"{"vodEnabled":true}"#.utf8))
        for f in FlayerLocalFeature.allCases { #expect(!decoded.allowsLocal(f)) }
    }

    @Test func theKeysAreSavedButNotExported() throws {
        var p = FlayerPreferences()
        for f in FlayerLocalFeature.allCases where f != .seriesTracks { p.setLocalFeature(f, to: true) }
        let saved = try JSONDecoder().decode(FlayerPreferences.self, from: JSONEncoder().encode(p))
        for f in FlayerLocalFeature.allCases where f != .seriesTracks { #expect(saved.isLocalFeatureOn(f)) }
        for key in Self.keys { #expect(FlayerPreferences.nonportableKeys.contains(key)) }
    }

    @Test func theMasterSwitchAndTheParentGateEveryFeature() {
        for f in FlayerLocalFeature.allCases {
            for master in [false, true] {
                var p = FlayerPreferences()
                p.vodEnabled = master
                p.setLocalFeature(f, to: true)
                if let parent = f.parent {
                    #expect(!p.allowsLocal(f), "\(f) needs its parent \(parent)")
                    p.setLocalFeature(parent, to: true)
                }
                #expect(p.allowsLocal(f) == master, "\(f) with the master \(master)")
                p.setLocalFeature(f, to: false)
                #expect(!p.allowsLocal(f))
            }
        }
        #expect(FlayerLocalFeature.fileOrganizer.parent == .cinema)
        #expect(FlayerLocalFeature.allCases.filter { $0.parent != nil } == [.fileOrganizer])
    }

    @Test func seriesTracksIsTheExistingKeyAndFollowsTheMaster() throws {
        var p = FlayerPreferences()
        p.setLocalFeature(.seriesTracks, to: true)
        #expect(p.rememberSeriesTracks)
        #expect(!p.allowsLocal(.seriesTracks), "the master switch is off")
        p.vodEnabled = true
        #expect(p.allowsLocal(.seriesTracks))
        let (session, prefs, folder) = try makeSession()
        defer { try? FileManager.default.removeItem(at: folder) }
        prefs.value.rememberSeriesTracks = true
        #expect(!session.controller.configuration.rememberSeriesTracks, "the playback setting is the AND of both")
        prefs.value.vodEnabled = true
        #expect(session.controller.configuration.rememberSeriesTracks)
        prefs.value.vodEnabled = false
        #expect(!session.controller.configuration.rememberSeriesTracks)
        #expect(prefs.value.rememberSeriesTracks, "the saved choice stays")
    }

    @Test func changesListOnlyTheFeaturesWhoseEffectiveValueMoved() {
        var old = FlayerPreferences()
        old.vodEnabled = true
        old.cinemaEnabled = true
        old.fileOrganizerEnabled = true
        var new = old
        new.vodEnabled = false
        let changed = FlayerLocalFeature.changes(from: old, to: new)
        #expect(changed.map(\.feature) == [.cinema, .fileOrganizer])
        #expect(changed.allSatisfy { !$0.enabled })
        new = old
        new.cinemaEnabled = false
        #expect(FlayerLocalFeature.changes(from: old, to: new).map(\.feature) == [.cinema, .fileOrganizer], "the organizer goes with its parent")
        new = old
        new.smartPlaylistsEnabled = false
        #expect(FlayerLocalFeature.changes(from: old, to: new).isEmpty, "a switch that was off for the master changes nothing")
    }

    @Test func switchingTheCinemaOffThroughTheStoreLeavesItsPage() throws {
        let (session, prefs, folder) = try makeSession()
        defer { try? FileManager.default.removeItem(at: folder) }
        prefs.value.vodEnabled = true
        prefs.setLocalFeature(.cinema, enabled: true)
        #expect(prefs.value.allowsLocal(.cinema))
        session.ui.navigation.select(.cinema)
        prefs.setLocalFeature(.cinema, enabled: false)
        #expect(session.ui.navigation.route == .home)
        #expect(!prefs.value.allowsLocal(.cinema))
    }

    @Test func turningAFeatureOffCallsTheSessionHook() throws {
        let (session, prefs, folder) = try makeSession()
        defer { try? FileManager.default.removeItem(at: folder) }
        prefs.value.vodEnabled = true
        prefs.setLocalFeature(.cinema, enabled: true)
        prefs.setLocalFeature(.fileOrganizer, enabled: true)
        prefs.setLocalFeature(.smartPlaylists, enabled: true)
        var calls: [(old: FlayerPreferences, new: FlayerPreferences)] = []
        session.localFeaturesObserver = { calls.append(($0, $1)) }
        prefs.setLocalFeature(.cinema, enabled: false)
        #expect(calls.count == 1, "one change of the store, one call")
        let call = try #require(calls.first)
        #expect(call.old.allowsLocal(.cinema) && call.old.allowsLocal(.fileOrganizer))
        #expect(!call.new.allowsLocal(.cinema) && !call.new.allowsLocal(.fileOrganizer))
        #expect(call.new.allowsLocal(.smartPlaylists), "a feature that did not move stays on")
        #expect(FlayerLocalFeature.changes(from: call.old, to: call.new).map(\.feature) == [.cinema, .fileOrganizer])
        prefs.setLocalFeature(.cinema, enabled: false)
        #expect(calls.count == 1, "a write that moves no effective switch calls nothing")
    }

    @Test func theRecommendedSetIsTheFourFeaturesAndReadsTheSavedChoices() {
        #expect(VodRecommendedSet.features == [.streamSearch, .sourceExplanations, .skipPoints, .seriesRate])
        var p = FlayerPreferences()
        #expect(VodRecommendedSet.isUntouched(p))
        #expect(!VodRecommendedSet.isFullyOn(p))
        for f in VodRecommendedSet.features { p.setVodOptIn(f, to: true) }
        #expect(VodRecommendedSet.isFullyOn(p))
        #expect(!VodRecommendedSet.isUntouched(p))
    }

    @Test func thePageModesFollowTheSwitchesAndAMissingModeFallsBackToSearch() {
        var a = VodPageAvailability()
        #expect(VodPageRules.modes(a) == [.search])
        #expect(!VodPageRules.showsModePicker(VodPageRules.modes(a)))
        a.browse = true; a.follow = true; a.creators = true
        #expect(VodPageRules.modes(a) == [.search, .browse, .follow, .creators])
        #expect(VodPageRules.showsModePicker(VodPageRules.modes(a)))
        a.follow = false
        #expect(VodPageRules.effectiveMode(stored: .follow, available: VodPageRules.modes(a)) == .search)
        #expect(VodPageRules.effectiveMode(stored: .browse, available: VodPageRules.modes(a)) == .browse)
    }

    @Test func theSettingsPageScrollsToItsSectionOrToTheMasterSwitch() {
        #expect(VodSettingsAnchor.scrollTarget(for: .follow, vodEnabled: true) == .follow)
        #expect(VodSettingsAnchor.scrollTarget(for: .follow, vodEnabled: false) == .master)
        #expect(VodSettingsAnchor.scrollTarget(for: .sources, vodEnabled: false) == .sources)
    }
}
