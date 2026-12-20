import Foundation
import Testing
@testable import Flayer

/// A session on a throw-away library, for the tests of the player chrome that need the session but no playback.
@MainActor final class PlayerChromeFixture {
    let session: FlayerSession
    let prefs: FlayerPreferencesStore
    let folder: URL
    /// A 影视 title key the codec accepts, with two episodes and a film address.
    nonisolated static let titleKey = "3f9a1c7e5b2d4086"

    init(features: Set<VodPlayerFeature> = [.skipPoints, .midrollSkips, .seriesRate, .hlsEdits, .autoNextEpisode], vodEnabled: Bool = true) throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-chrome-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let controller = PlaybackCoordinator(
            configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        session = FlayerSession(controller: controller)
        prefs = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("preferences.json"))
        prefs.value.vodEnabled = vodEnabled
        prefs.attach(to: session)
        session.vodPlayerFeatureEnabled = { features.contains($0) }
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    static func url(episode: Int = 5, key: String = titleKey) -> URL {
        VodURLCodec.encode(VodStableIdentity(titleKey: key, episodeNumber: episode, displayName: "episode-\(episode)"))!
    }

    /// The item of the 影视 episode is the one that plays, and ready.
    func play(episode: Int = 5, identity: UInt64 = 1) {
        session.noteVodPlaybackItem(url: Self.url(episode: episode), identity: identity, isReady: true)
    }

    var osdText: String? { session.ui.osd?.text }

    /// Runs `body` with the render root and an in-memory defaults store of its own. Kept in a file that does not import SwiftUI: with
    /// that import the compiler warns that `UserDefaults` is not `Sendable` at the task-local call.
    static func withIsolatedRender<T>(root: URL, _ body: () throws -> T) rethrows -> T {
        let inMemory = FlayerInMemoryDefaults()
        return try FlayerUITestEnvironment.$renderRoot.withValue(root) {
            try FlayerUITestEnvironment.$renderDefaults.withValue(inMemory, operation: body)
        }
    }
}

@Suite("影视 player events reach the interface in one place", .serialized)
@MainActor struct VodPlayerEventDispatchTests {
    private func undo(_ id: UUID = UUID(), from: Double, to: Double, terminal: Bool = false) -> VodSkipUndo {
        VodSkipUndo(id: id, titleKey: PlayerChromeFixture.titleKey, from: from, to: to, windowSeconds: 5, isTerminal: terminal)
    }

    @Test func editedPlaylistNotesTheAdStatusAndSaysItInTheOSD() throws {
        let f = try PlayerChromeFixture()
        f.session.handleVodPlayerEvent(.editedPlaylist(skippedSegments: 3))
        #expect(f.session.ui.vodPlayback.adStatus == .skipped(3))
        #expect(f.osdText == FlayerL10n.display(FL("已跳过 3 个广告片段")) && f.session.ui.osd?.symbol == "scissors")
        f.session.ui.osd = nil
        f.session.handleVodPlayerEvent(.editedPlaylist(skippedSegments: 0))
        #expect(f.session.ui.vodPlayback.adStatus == .skipped(0) && f.session.ui.osd == nil, "nothing was cut: no toast")
    }

    @Test func theAdToastFollowsTheAdSwitch() throws {
        let f = try PlayerChromeFixture(features: [.skipPoints])
        f.session.handleVodPlayerEvent(.editedPlaylist(skippedSegments: 2))
        #expect(f.session.ui.osd == nil, "the ad switch is off: no toast")
        #expect(f.session.ui.vodPlayback.adStatus == .skipped(2))
    }

    @Test func aPlaylistThatWasNotChangedIsOnlyWrittenDown() throws {
        let f = try PlayerChromeFixture()
        for reason in [VodHLSDisposition.unchanged, .ambiguous, .unsupported, .noProgramme] {
            f.session.handleVodPlayerEvent(.hlsNotApplied(reason: reason))
            #expect(f.session.ui.vodPlayback.adStatus == .notApplied(reason))
        }
        #expect(f.session.ui.osd == nil && f.session.ui.actionNotice == nil, "this never reaches the picture")
    }

    @Test func aSkipRequestAloneChangesNothing() throws {
        let f = try PlayerChromeFixture()
        f.session.handleVodPlayerEvent(.skipRequested(titleKey: PlayerChromeFixture.titleKey, from: 0, to: 90))
        #expect(f.session.ui.osd == nil && f.session.ui.actionNotice == nil, "the notice waits for the undo window")
    }

    @Test func aSkipWithAnUndoWindowShowsTheNoticeOfItsKind() throws {
        let f = try PlayerChromeFixture()
        try f.session.vodPlayback.profiles.setMarkers(VodSkipPoints(introEnd: 90, outroStart: 1300, middle: [VodMarkerInterval(start: 400, end: 460)]),
                                                      for: PlayerChromeFixture.titleKey)
        let cases: [(VodSkipUndo, VodSkipKind)] = [
            (undo(from: 0, to: 90), .intro),
            (undo(from: 400, to: 460), .midroll),
            (undo(from: 1300, to: 1400, terminal: true), .outro),
        ]
        for (event, kind) in cases {
            f.session.handleVodPlayerEvent(.skipUndoAvailable(event))
            let notice = try #require(f.session.ui.actionNotice)
            #expect(notice.text == VodSkipRules.skippedText(kind) && notice.symbol == "forward.end")
            #expect(notice.actionTitle == FL("撤销") && notice.action == .undoSkip(event.id))
            #expect(!notice.pausesOnHover, "the backend's window does not stretch with the pointer")
            #expect(abs(notice.deadline.timeIntervalSinceNow - 5) < 1)
            #expect(f.session.pendingPlayerUndoTitle == VodSkipRules.undoTitle(kind))
        }
        #expect(f.session.ui.osd == nil, "the toast is for the notice's absence only")
    }

    @Test func aSkipThatEndedRetiresOnlyItsOwnNotice() throws {
        let f = try PlayerChromeFixture()
        let first = undo(from: 0, to: 90)
        f.session.handleVodPlayerEvent(.skipUndoAvailable(first))
        f.session.handleVodPlayerEvent(.skipUndoEnded(id: UUID()))
        #expect(f.session.ui.actionNotice != nil && f.session.pendingPlayerUndoTitle != nil, "another skip's end leaves this one")
        f.session.handleVodPlayerEvent(.skipUndoEnded(id: first.id))
        #expect(f.session.ui.actionNotice == nil && f.session.pendingPlayerUndoTitle == nil)
    }

    @Test func undoingASkipThatTheBackendNoLongerHoldsSaysItExpired() throws {
        let f = try PlayerChromeFixture()
        f.session.handleVodPlayerEvent(.skipUndoAvailable(undo(from: 0, to: 90)))
        #expect(!f.session.undoPendingPlayerAction())
        #expect(f.session.ui.actionNotice == nil && f.session.pendingPlayerUndoTitle == nil)
        #expect(f.osdText == FlayerL10n.display(FL("撤销已过期")) && f.session.ui.osd?.symbol == "exclamationmark.triangle")
        #expect(!f.session.undoPendingPlayerAction(), "nothing is pending any more")
    }

    @Test func advancingForgetsTheNextEpisodeAndSaysNothing() throws {
        let f = try PlayerChromeFixture()
        f.session.ui.vodPlayback.nextEpisodeNumber = 6
        f.session.handleVodPlayerEvent(.advanced(titleKey: PlayerChromeFixture.titleKey, episode: 6))
        #expect(f.session.ui.vodPlayback.nextEpisodeNumber == nil && f.session.ui.osd == nil)
    }

    @Test func aProfileErrorIsHandledOncePerItem() throws {
        let f = try PlayerChromeFixture()
        f.play()
        f.session.handleVodPlayerEvent(.profileError(.storageUnavailable))
        let first = try #require(f.session.ui.osd)
        #expect(first.text == FlayerL10n.display(VodPlayerErrorText.message(.storageUnavailable, context: .playback)))
        #expect(first.symbol == "exclamationmark.triangle" && f.session.ui.vodPlayback.profileError == .storageUnavailable)
        f.session.ui.osd = nil
        f.session.handleVodPlayerEvent(.profileError(.invalidRate))
        #expect(f.session.ui.osd == nil && f.session.ui.vodPlayback.profileError == .storageUnavailable, "the second one of the same item is not reported")
        f.play(episode: 6, identity: 2)
        f.session.handleVodPlayerEvent(.profileError(.invalidRate))
        #expect(f.session.ui.vodPlayback.profileError == .invalidRate && f.session.ui.osd != nil, "the next item reports again")
    }

    @Test func theAnimeSelectionOnlyRefreshesWhatReadsIt() throws {
        let f = try PlayerChromeFixture()
        let before = f.session.ui.vodPlayback.revision
        f.session.handleVodPlayerEvent(.animeSelection(nil))
        #expect(f.session.ui.vodPlayback.revision == before + 1 && f.session.ui.osd == nil)
    }

    // MARK: The item, its facts, the markers and the undo of a clear

    @Test func anotherItemClearsWhatWasNotedAboutTheLastOne() throws {
        let f = try PlayerChromeFixture()
        f.play()
        f.session.handleVodPlayerEvent(.editedPlaylist(skippedSegments: 1))
        f.session.ui.vodPlayback.midrollDraftStart = 100
        f.session.ui.vodPlayback.announcedPromotion = VodLinePromotion(titleKey: PlayerChromeFixture.titleKey, episode: 5, sourceID: UUID(), lineName: "线路 2", height: 1080) // l10n-ignore
        f.session.ui.vodPlayback.nextEpisodeNumber = 6
        f.session.noteVodPlaybackItem(url: PlayerChromeFixture.url(), identity: 1, isReady: true)
        #expect(f.session.ui.vodPlayback.adStatus == .skipped(1), "the same item keeps its facts")
        f.play(episode: 6, identity: 2)
        let state = f.session.ui.vodPlayback
        #expect(state.adStatus == nil && state.midrollDraftStart == nil && state.announcedPromotion == nil && state.nextEpisodeNumber == nil)
        #expect(state.titleKey == PlayerChromeFixture.titleKey && state.episodeNumber == 6 && state.itemIdentity == 2)
    }

    @Test func anotherItemTakesTheNoticeOfTheLastOneAwayAndNotTheNoticeOfItsOwn() throws {
        let f = try PlayerChromeFixture()
        f.play()
        f.session.handleVodPlayerEvent(.skipUndoAvailable(undo(from: 0, to: 90)))
        #expect(f.session.ui.actionNotice != nil && f.session.pendingPlayerUndoTitle != nil)
        f.session.noteVodPlaybackItem(url: PlayerChromeFixture.url(), identity: 1, isReady: true)
        #expect(f.session.ui.actionNotice != nil, "the same item keeps its notice")
        f.play(episode: 6, identity: 2)
        #expect(f.session.ui.actionNotice == nil && f.session.pendingPlayerUndoTitle == nil, "the notice of the last item is gone")
        let own = FlayerActionNoticeItem(symbol: "sparkles", text: "晴空物语", actionTitle: FL("线路…"), action: .openLinePanel,
                                         deadline: Date().addingTimeInterval(60), pausesOnHover: true)
        f.session.ui.showActionNotice(own)
        f.session.noteVodPlaybackItem(url: PlayerChromeFixture.url(episode: 6), identity: 2, isReady: true)
        #expect(f.session.ui.actionNotice?.id == own.id, "a notice of the new item stays while that item plays")
        f.session.ui.dismissActionNotice()
    }

    @Test func anythingButAVodItemResetsTheStateAndTheNotice() throws {
        let f = try PlayerChromeFixture()
        f.play()
        f.session.handleVodPlayerEvent(.skipUndoAvailable(undo(from: 0, to: 90)))
        f.session.noteVodPlaybackItem(url: URL(fileURLWithPath: "/tmp/星环战记.mkv"), identity: 3, isReady: true) // l10n-ignore
        #expect(f.session.ui.vodPlayback == FlayerVodPlaybackUIState() && f.session.ui.actionNotice == nil && f.session.pendingPlayerUndoTitle == nil)
        f.session.noteVodPlaybackItem(url: nil, identity: nil, isReady: false)
        #expect(f.session.ui.vodPlayback == FlayerVodPlaybackUIState())
    }

    @Test func theMarkersOfTheTitleAreReadWhenTheItemChangesAndTheSwitchDecidesWhetherTheyAre() throws {
        let f = try PlayerChromeFixture()
        let points = VodSkipPoints(introEnd: 90, outroStart: 1300)
        try f.session.vodPlayback.profiles.setMarkers(points, for: PlayerChromeFixture.titleKey)
        f.play()
        #expect(f.session.ui.vodPlayback.markers == points && !f.session.ui.vodPlayback.markersUnreadable)
        let off = try PlayerChromeFixture(features: [])
        off.play()
        #expect(off.session.ui.vodPlayback.markers == nil, "the skip switch is off: nothing is read")
        f.session.vodPlayerFeatureEnabled = { _ in false }
        f.session.refreshVodSkipMarkers()
        #expect(f.session.ui.vodPlayback.markers == nil, "a switch turned off mid-playback takes the markers away")
    }

    @Test func aSeriesSpeedIsAnnouncedOncePerItem() throws {
        let f = try PlayerChromeFixture()
        try f.session.vodPlayback.profiles.setRate(1.5, for: PlayerChromeFixture.titleKey)
        f.session.noteVodPlaybackItem(url: PlayerChromeFixture.url(), identity: 1, isReady: false)
        #expect(f.session.ui.osd == nil, "only a ready item announces")
        f.session.noteVodPlaybackItem(url: PlayerChromeFixture.url(), identity: 1, isReady: true)
        #expect(f.osdText == FlayerL10n.display(FL("按本剧习惯：\(FlayerFormat.rate(1.5))")) && f.session.ui.osd?.symbol == "speedometer")
        f.session.ui.osd = nil
        f.session.noteVodPlaybackItem(url: PlayerChromeFixture.url(), identity: 1, isReady: true)
        #expect(f.session.ui.osd == nil, "once per item")
        try f.session.vodPlayback.profiles.setRate(1, for: PlayerChromeFixture.titleKey)
        f.play(episode: 6, identity: 2)
        #expect(f.session.ui.osd == nil, "a series speed of 1× is not worth a word")
    }

    @Test func aFilmKeepsNoSeriesSpeedAndSaysNothing() throws {
        let f = try PlayerChromeFixture()
        try f.session.vodPlayback.profiles.setRate(2, for: PlayerChromeFixture.titleKey)
        f.session.noteVodPlaybackItem(url: PlayerChromeFixture.url(episode: 0), identity: 1, isReady: true)
        #expect(f.session.ui.osd == nil)
    }

    @Test func clearingTheMarkersCanBeUndoneFromTheNoticeAndTheMenu() throws {
        let f = try PlayerChromeFixture()
        let points = VodSkipPoints(introEnd: 90, outroStart: 1300, middle: [VodMarkerInterval(start: 400, end: 460)])
        try f.session.vodPlayback.profiles.setMarkers(points, for: PlayerChromeFixture.titleKey)
        f.play()
        f.session.clearVodSkipPoints()
        #expect(try f.session.vodPlayback.profiles.markers(for: PlayerChromeFixture.titleKey) == VodSkipPoints())
        let notice = try #require(f.session.ui.actionNotice)
        #expect(notice.text == FL("已清除本剧跳过点") && notice.pausesOnHover && notice.action == .restoreMarkers(titleKey: PlayerChromeFixture.titleKey, points))
        #expect(f.session.pendingPlayerUndoTitle == FL("撤销清除跳过点"))
        #expect(f.session.undoPendingPlayerAction())
        #expect(try f.session.vodPlayback.profiles.markers(for: PlayerChromeFixture.titleKey) == points)
        #expect(f.session.ui.actionNotice == nil && f.session.pendingPlayerUndoTitle == nil && f.session.ui.vodPlayback.markers == points)
        #expect(f.session.ui.osd == nil, "the undo of a clear has no toast")
    }

    @Test func aFilmSaysFilmWhereASeriesSaysSeries() throws {
        let f = try PlayerChromeFixture()
        try f.session.vodPlayback.profiles.setMarkers(VodSkipPoints(introEnd: 30), for: PlayerChromeFixture.titleKey)
        f.session.noteVodPlaybackItem(url: PlayerChromeFixture.url(episode: 0), identity: 1, isReady: true)
        f.session.clearVodSkipPoints()
        #expect(f.session.ui.actionNotice?.text == FL("已清除本片跳过点"))
    }

    @Test func removingOnePointCanBeUndoneAndNothingToClearIsQuiet() throws {
        let f = try PlayerChromeFixture()
        f.play()
        f.session.clearVodSkipPoints()
        #expect(f.session.ui.actionNotice == nil, "no points: nothing was cleared")
        let points = VodSkipPoints(introEnd: 90, outroStart: 1300)
        try f.session.vodPlayback.profiles.setMarkers(points, for: PlayerChromeFixture.titleKey)
        f.session.removeVodSkipPoint(.intro)
        #expect(try f.session.vodPlayback.profiles.markers(for: PlayerChromeFixture.titleKey) == VodSkipPoints(outroStart: 1300))
        #expect(f.session.ui.actionNotice?.text == FL("已移除这个跳过点") && f.session.pendingPlayerUndoTitle == FL("撤销移除跳过点"))
        #expect(f.session.undoPendingPlayerAction())
        #expect(try f.session.vodPlayback.profiles.markers(for: PlayerChromeFixture.titleKey) == points)
    }

    @Test func withoutAVodItemOnThePlayerTheMenusHaveNothingToOffer() throws {
        let f = try PlayerChromeFixture()
        f.play()
        f.session.markVodSkip(.introEnd)
        #expect(f.session.ui.osd == nil, "no 影视 media is on the player: the menu is not present, nothing happens")
        #expect(try f.session.vodPlayback.profiles.markers(for: PlayerChromeFixture.titleKey) == VodSkipPoints())
        #expect(!f.session.vodSkipMenuState().isPresent && f.session.vodRateMemory == nil)
    }

    @Test func theBackendDeliversItsEventsToTheDispatcherThroughItsOwnReceiver() throws {
        let f = try PlayerChromeFixture()
        f.session.vodPlayback.onEvent(.editedPlaylist(skippedSegments: 4))
        #expect(f.session.ui.vodPlayback.adStatus == .skipped(4))
        #expect(f.osdText == FlayerL10n.display(FL("已跳过 4 个广告片段")))
    }

    @Test func theSkipMarksAreSaidInTheirOwnWordsWithTheNonPersistentSuffix() throws {
        let f = try PlayerChromeFixture()
        let t = FlayerFormat.time(90)
        #expect(f.session.rememberedText(.introEnd, at: 90, start: nil, persistent: true) == FL("已记住片头结束点 \(t)"))
        #expect(f.session.rememberedText(.introEnd, at: 90, start: nil, persistent: false) == FL("已记住片头结束点 \(t)（退出 Flayer 后失效）"))
        #expect(f.session.rememberedText(.outroStart, at: 90, start: nil, persistent: true) == FL("已记住片尾开始点 \(t)"))
        #expect(f.session.rememberedText(.outroStart, at: 90, start: nil, persistent: false) == FL("已记住片尾开始点 \(t)（退出 Flayer 后失效）"))
        let from = FlayerFormat.time(40)
        #expect(f.session.rememberedText(.midrollEnd, at: 90, start: 40, persistent: true) == FL("已记住片中段 \(from)–\(t)"))
        #expect(f.session.rememberedText(.midrollEnd, at: 90, start: 40, persistent: false) == FL("已记住片中段 \(from)–\(t)（退出 Flayer 后失效）"))
        #expect(f.session.rememberedText(.midrollStart, at: 90, start: nil, persistent: true) == FL("片中段起点 \(t)，到结束处再选“片中段到这里结束”"))
    }

    @Test func theSeriesSpeedIsRememberedAndForgottenWithItsOwnWords() throws {
        let f = try PlayerChromeFixture()
        f.session.model.media = FlayerMediaInfo(title: "t", sourceURL: PlayerChromeFixture.url(), isLive: false, isAudioOnly: false, engine: .mpv, renderer: "fake")
        f.play()
        f.session.model.rate = 1.5
        f.session.setVodRateMemory(true)
        #expect(try f.session.vodPlayback.profiles.rate(for: PlayerChromeFixture.titleKey) == 1.5)
        #expect(f.osdText == FlayerL10n.display(FL("本剧记住 \(FlayerFormat.rate(1.5))")))
        f.session.setVodRateMemory(false)
        #expect(try f.session.vodPlayback.profiles.rate(for: PlayerChromeFixture.titleKey) == nil)
        #expect(f.osdText == FlayerL10n.display(FL("本剧不再记住倍速")))
        try f.session.vodPlayback.profiles.setRate(2, for: PlayerChromeFixture.titleKey)
        f.session.restoreDefaultVodRate()
        #expect(try f.session.vodPlayback.profiles.rate(for: PlayerChromeFixture.titleKey) == nil)
        #expect(f.osdText == FlayerL10n.display(FL("已恢复默认倍速")))
    }
}
