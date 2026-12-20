import AppKit
import Foundation
import Testing
@testable import Flayer

/// Every local tool exists only while its own switch and the master switch above it are on (completion condition 7). The windows are
/// never opened here: the rules say which ones to close, and a refused `present` leaves nothing behind.
@Suite("Local tools gating", .serialized)
@MainActor struct LocalToolsGatingTests {
    private func preferences(master: Bool, sync: Bool, smart: Bool, patterns: Bool) -> FlayerPreferences {
        var p = FlayerPreferences()
        p.vodEnabled = master
        p.setLocalFeature(.subtitleSync, to: sync)
        p.setLocalFeature(.smartPlaylists, to: smart)
        p.setLocalFeature(.episodePatterns, to: patterns)
        return p
    }

    private func session() throws -> FlayerSession {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-localtools-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let controller = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                             playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
                                             library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        return FlayerSession(controller: controller)
    }

    private nonisolated static let combinations: [(Bool, Bool, Bool)] = (0..<8).map { ($0 & 1 != 0, $0 & 2 != 0, $0 & 4 != 0) }

    @Test(arguments: LocalToolsGatingTests.combinations)
    func onlyTheToolsWhoseSwitchIsOffAreClosed(_ sync: Bool, _ smart: Bool, _ patterns: Bool) {
        let p = preferences(master: true, sync: sync, smart: smart, patterns: patterns)
        var expected: [String] = []
        if !sync { expected.append("subtitle-sync") }
        if !smart { expected.append("smart-playlists") }
        if !patterns { expected.append("episode-patterns") }
        #expect(FlayerUtilityWindows.localToolWindows(disabledIn: p) == expected)
    }

    @Test(arguments: LocalToolsGatingTests.combinations)
    func theMasterSwitchOffClosesAllThree(_ sync: Bool, _ smart: Bool, _ patterns: Bool) {
        let p = preferences(master: false, sync: sync, smart: smart, patterns: patterns)
        #expect(FlayerUtilityWindows.localToolWindows(disabledIn: p) == ["subtitle-sync", "smart-playlists", "episode-patterns"])
    }

    @Test func theOnlineSubtitleWindowHasNoSwitchAndIsNeverClosedByThem() {
        for master in [true, false] {
            let p = preferences(master: master, sync: false, smart: false, patterns: false)
            #expect(!FlayerUtilityWindows.localToolWindows(disabledIn: p).contains("online-subtitles"))
        }
    }

    @Test func closingWithNothingOpenChangesNothing() {
        let before = FlayerUtilityWindows.visibleTestIdentifiers
        FlayerUtilityWindows.closeLocalTools(disabledIn: preferences(master: false, sync: false, smart: false, patterns: false))
        LocalToolsHooks.closeLocalTools(disabledIn: preferences(master: true, sync: false, smart: true, patterns: false))
        #expect(FlayerUtilityWindows.visibleTestIdentifiers == before)
    }

    @Test func theEpisodePatternsWindowOpensOnlyWithBothSwitches() {
        #expect(EpisodePatternsPanel.isAllowed(preferences(master: true, sync: false, smart: false, patterns: true)))
        #expect(!EpisodePatternsPanel.isAllowed(preferences(master: true, sync: true, smart: true, patterns: false)))
        #expect(!EpisodePatternsPanel.isAllowed(preferences(master: false, sync: true, smart: true, patterns: true)))
    }

    @Test func aRefusedPresentOfTheEpisodePatternsWindowCreatesNoWindowAndNoController() throws {
        let session = try session()
        let title = TitleDetailLocal(titleKey: "k", displayTitle: "雾港的回声", year: 2021, kind: .series, files: [], fileExists: { _ in true })  // l10n-ignore
        for p in [preferences(master: true, sync: true, smart: true, patterns: false), preferences(master: false, sync: true, smart: true, patterns: true)] {
            EpisodePatternsPanel.present(session: session, title: title, group: nil, preferences: p)
            #expect(FlayerUtilityWindows.window(id: EpisodePatternsPanel.windowID) == nil)
            #expect(EpisodePatternsRegistry.controller == nil)
        }
    }

    @Test func theSubtitleSyncWindowOpensOnlyWithBothSwitches() {
        #expect(LocalSubtitleSyncPanel.isAllowed(preferences(master: true, sync: true, smart: false, patterns: false)))
        #expect(!LocalSubtitleSyncPanel.isAllowed(preferences(master: true, sync: false, smart: true, patterns: true)))
        #expect(!LocalSubtitleSyncPanel.isAllowed(preferences(master: false, sync: true, smart: true, patterns: true)))
    }

    @Test func aRefusedPresentOfTheSubtitleSyncWindowCreatesNoWindowAndNoController() throws {
        let session = try session()
        for p in [preferences(master: true, sync: false, smart: true, patterns: true), preferences(master: false, sync: true, smart: true, patterns: true)] {
            LocalSubtitleSyncPanel.present(session: session, preferences: p)
            #expect(FlayerUtilityWindows.window(id: LocalSubtitleSyncPanel.windowID) == nil)
            #expect(LocalSubtitleSyncRegistry.controller == nil)
        }
    }

    @Test func theSmartPlaylistWindowOpensOnlyWithBothSwitches() {
        #expect(SmartPlaylistWindow.isAllowed(preferences(master: true, sync: false, smart: true, patterns: false)))
        #expect(!SmartPlaylistWindow.isAllowed(preferences(master: true, sync: true, smart: false, patterns: true)))
        #expect(!SmartPlaylistWindow.isAllowed(preferences(master: false, sync: true, smart: true, patterns: true)))
    }

    @Test func aRefusedPresentOfTheSmartPlaylistWindowCreatesNoWindowAndNoController() throws {
        let session = try session()
        for p in [preferences(master: true, sync: true, smart: false, patterns: true), preferences(master: false, sync: true, smart: true, patterns: true)] {
            SmartPlaylistWindow.present(session: session, preferences: p)
            #expect(FlayerUtilityWindows.window(id: SmartPlaylistWindow.windowID) == nil)
            #expect(SmartPlaylistWindowRegistry.controller == nil)
        }
    }

    private nonisolated static let allSwitches: [(Bool, Bool, Bool, Bool)] = (0..<16).map { ($0 & 1 != 0, $0 & 2 != 0, $0 & 4 != 0, $0 & 8 != 0) }

    /// The entry rule behind every menu item, command and button: a tool is allowed exactly when the master switch and its own
    /// switch are on, whatever the other two switches say (the menu and the shortcut read this same rule; they are T0's files).
    @Test(arguments: LocalToolsGatingTests.allSwitches)
    func eachToolIsAllowedExactlyWhenTheMasterAndItsOwnSwitchAreOn(_ master: Bool, _ sync: Bool, _ smart: Bool, _ patterns: Bool) {
        let p = preferences(master: master, sync: sync, smart: smart, patterns: patterns)
        #expect(LocalSubtitleSyncPanel.isAllowed(p) == (master && sync))
        #expect(SmartPlaylistWindow.isAllowed(p) == (master && smart))
        #expect(EpisodePatternsPanel.isAllowed(p) == (master && patterns))
    }

    /// Every entry point of the tools in the menus (hidden and so also not enabled: a hidden item's shortcut does nothing), the open
    /// windows (closed) and the windows themselves (a refused `present`) follows the master switch and the tool's own switch. The
    /// inspector entry of the intro/outro window reads `EpisodePatternsPanel.isAllowed`, which the first line checks (it belongs to T10).
    @Test(arguments: LocalToolsGatingTests.allSwitches)
    func everyEntryPointIsAbsentWhenItsSwitchOrTheMasterSwitchIsOff(_ master: Bool, _ sync: Bool, _ smart: Bool, _ patterns: Bool) {
        let p = preferences(master: master, sync: sync, smart: smart, patterns: patterns)
        #expect(EpisodePatternsPanel.isAllowed(p) == (master && patterns))

        var input = FlayerMenuGateInput(preferences: p)
        input.isLocalFilePlayback = true
        let gate = FlayerMenuGate.state(input)
        #expect(gate[.smartPlaylists].isVisible == (master && smart))
        #expect(gate[.smartPlaylists].isEnabled == (master && smart))
        #expect(gate[.subtitleSync].isVisible == (master && sync))
        #expect(gate[.subtitleSync].isEnabled == (master && sync))

        var closed: [String] = []
        if !(master && sync) { closed.append("subtitle-sync") }
        if !(master && smart) { closed.append("smart-playlists") }
        if !(master && patterns) { closed.append("episode-patterns") }
        #expect(FlayerUtilityWindows.localToolWindows(disabledIn: p) == closed)
    }

    @Test func theWindowIdsOfTheToolsAreTheOnesTheClosingRulesUse() {
        #expect(SmartPlaylistWindow.windowID == "smart-playlists")
        #expect(LocalSubtitleSyncPanel.windowID == "subtitle-sync")
        #expect(EpisodePatternsPanel.windowID == "episode-patterns")
    }
}
