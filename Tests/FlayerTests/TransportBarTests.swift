import SwiftUI
import Testing
@testable import Flayer

@MainActor
@Suite("Transport bar tiers")
struct TransportBarTests {
    private typealias Control = TransportBarView.Control
    private typealias Source = TransportBarView.Source

    private func controls(_ width: CGFloat, _ source: Source = .init()) -> [Control] {
        TransportBarView.fit(width: width, source: source, scale: 1).controls
    }
    private let full: CGFloat = 1100, medium: CGFloat = 640, compact: CGFloat = 520, smallest: CGFloat = 320

    /// By what the texts measure, not by fixed widths: the four words stand in every window that has room for them.
    @Test func theRowGivesWayInOneOrderAsItGetsNarrower() throws {
        try FlayerL10n.$override.withValue(.zhHans) {
            let film = Source(duration: 7200)
            for width in [full, 700, medium] { #expect(controls(width, film) == [.seekBack, .play, .seekForward, .time, .volume, .words, .fullscreen], "\(width)") }
            #expect(controls(smallest, film) == [.play, .time, .volume, .options, .fullscreen])
            let all = Source(queueCount: 3, duration: 7200, speed: 1.5, airPlayShown: true, canPictureInPicture: true)
            let order: [Control] = [.words, .previous, .next, .seekBack, .pictureInPicture, .airPlay, .speed]
            var gone: [Control] = []
            for width in stride(from: CGFloat(1200), through: 300, by: -1) {
                let row = TransportBarView.fit(width: width, source: all, scale: 1)
                #expect(TransportBarView.width(of: row, source: all) <= width - RoomMetrics.playerRowLead - RoomMetrics.playerRowTrail, "\(width) \(row)")
                #expect(row.controls.filter { [.play, .time, .volume, .fullscreen].contains($0) } == [.play, .time, .volume, .fullscreen], "\(width)")
                #expect(row.contains(.previous) == row.contains(.next), "they go together: \(width)")
                for control in order where !row.contains(control) && !gone.contains(control) { gone.append(control) }
            }
            #expect(gone == order)
        }
    }

    /// The bar of the volume has what is empty beside the speaker, up to its full length: nothing gives way to it.
    @Test func theBarOfTheVolumeHasTheEmptyPartOfTheRow() {
        FlayerL10n.$override.withValue(.zhHans) {
            let film = Source(duration: 7200), queue = Source(queueCount: 3, duration: 7200, canPictureInPicture: true)
            for source in [film, queue, Source(queueCount: 3, duration: 7200, speed: 1.5, airPlayShown: true, canPictureInPicture: true)] {
                for width in stride(from: CGFloat(1200), through: 300, by: -1) {
                    let row = TransportBarView.fit(width: width, source: source, scale: 1), bar = TransportBarView.volumeBar(width: width, source: source, fit: row)
                    let room = width - RoomMetrics.playerRowLead - RoomMetrics.playerRowTrail
                    var other = row
                    other.hasVolumeBar.toggle()
                    if row.hasVolumeBar {
                        #expect(bar >= RoomMetrics.playerVolumeLeast && bar <= RoomMetrics.playerVolumeBar, "\(width) \(bar)")
                        #expect(TransportBarView.width(of: other, source: source) + bar + RoomMetrics.playerVolumeEnd * 2 <= room, "\(width) \(bar)")
                    } else {
                        #expect(bar == 0 && TransportBarView.width(of: other, source: source) > room, "there is no room for it: \(width)")
                    }
                }
            }
            func bar(_ width: CGFloat, _ source: Source) -> CGFloat { TransportBarView.volumeBar(width: width, source: source, fit: TransportBarView.fit(width: width, source: source, scale: 1)) }
            #expect(bar(full, film) == RoomMetrics.playerVolumeBar && bar(full, queue) == RoomMetrics.playerVolumeBar)
            // A small window with all that a film of a queue has.
            #expect(controls(798, queue) == [.previous, .seekBack, .play, .seekForward, .next, .time, .volume, .words, .pictureInPicture, .fullscreen] && bar(798, queue) > 0)
            // The four words come before it.
            #expect(controls(medium, film).contains(.words) && bar(medium, film) == 0)
            #expect(controls(600, film).contains(.options) && bar(600, film) > 0)
        }
    }

    @Test func whatIsOnlySometimesOfUseStandsAfterTheTime() {
        let all = Source(queueCount: 3, speed: 1.5, airPlayShown: true, canPictureInPicture: true)
        #expect(controls(full, all) == [.previous, .seekBack, .play, .seekForward, .next, .time, .speed, .airPlay, .volume, .words, .pictureInPicture, .fullscreen])
        #expect(!controls(full, .init(queueCount: 1)).contains(.next) && !controls(full, .init(queueCount: 1)).contains(.previous))
        #expect(!controls(full).contains(.airPlay) && !controls(full).contains(.speed))
    }

    @Test func aLiveStreamHasNoSeekButtonsItCannotUseAndGoesBackToLiveOnlyWithAWindow() {
        let broadcast = controls(full, .init(canSeek: false, isLive: true, duration: nil))
        #expect(broadcast == [.play, .liveState, .volume, .words, .fullscreen])
        let window = controls(full, .init(canSeek: true, isLive: true))
        #expect(window == [.seekBack, .play, .seekForward, .time, .backToLive, .volume, .words, .fullscreen])
    }

    @Test func everyTierKeepsPlayAWayToTheListsAndFullscreen() {
        for width in [full, medium, compact, smallest] {
            let list = controls(width)
            #expect(list.last == .fullscreen && list.filter { $0 == .play }.count == 1)
            #expect(list.contains(.words) != list.contains(.options))
        }
        // Whatever plays, in every language, in the narrowest window, at the usual and at the largest text.
        for language in FlayerL10n.Language.allCases {
            FlayerL10n.$override.withValue(language) {
                let states = [(false, false, false), (true, false, false), (false, true, false), (false, false, true)]
                let badges = states.map { LiveBadgeRules.title(paused: $0.0, behind: $0.1, returning: $0.2) }
                let broadcasts = badges.map { Source(canSeek: false, isLive: true, duration: nil, badge: $0, latency: "00.0 s", elapsed: "00:00:00") }
                let films = [Source(duration: 7200), Source(queueCount: 3, canSeek: true, isLive: true, duration: 7200, airPlayShown: true, canPictureInPicture: true)]
                for var source in broadcasts + films {
                    for speed in [nil, 1.25] as [Double?] {
                        source.speed = speed
                        for scale: CGFloat in [1, 1.5] {
                            let row = TransportBarView.fit(width: smallest, source: source, scale: scale), label = "\(language) \(source) \(scale) \(row)"
                            #expect(row.controls.filter { [.play, .options, .fullscreen].contains($0) } == [.play, .options, .fullscreen], "\(label)")
                            #expect(TransportBarView.width(of: row, source: source) <= smallest - RoomMetrics.playerRowLead - RoomMetrics.playerRowTrail, "\(label)")
                            if !source.hasLength { #expect(row.contains(.liveState), "\(label)") }
                            #expect(row.contains(.time) || row.contains(.liveState) || row.isOptionsSign, "the word becomes a sign before the time goes: \(label)")
                        }
                    }
                }
            }
        }
    }

    /// The words are a way of showing the tabs: every tab that a command can ask for has its word, and opens under it.
    @Test func everyTabOfTheInspectorHasItsWord() {
        for isLive in [false, true] {
            for tab in FlayerInspectorTab.allCases where tab != .live || isLive {
                #expect(PlayerWord(tab: tab).tabs(isLive: isLive).contains(tab), "\(tab), live \(isLive)")
            }
        }
        #expect(PlayerWord.chapters.title(isLive: true) == FL("直播") && PlayerWord.chapters.title(isLive: false) == FL("章节"))
        #expect(PlayerWord.chapters.tabs(isLive: true).first == .live && PlayerWord.chapters.tabs(isLive: false).first == .chapters)
    }

    @Test func aWordOpensChangesAndCloses() {
        let ui = FlayerUIState()
        ui.press(.subtitles, isLive: false)
        #expect(ui.inspectorVisible && ui.inspectorTab == .subtitles)
        ui.press(.picture, isLive: false)
        #expect(ui.inspectorVisible && ui.inspectorTab == .video)
        ui.inspectorTab = .info
        ui.press(.picture, isLive: false)
        #expect(!ui.inspectorVisible, "the word of the open list closes it, whichever of its lists is up")
    }
}

@Suite("Seek bar geometry")
struct ScrubberGeometryTests {
    @Test func nothingIsPlacedWhileTheDurationIsUnknown() {
        // A stream that is still loading reports buffered seconds before it reports a duration.
        #expect(ScrubberGeometry.span(from: 0, to: 5, duration: nil, width: 600) == nil)
        #expect(ScrubberGeometry.span(from: 0, to: 5, duration: 0, width: 600) == nil)
        #expect(ScrubberGeometry.span(from: 0, to: 5, duration: .infinity, width: 600) == nil)
        #expect(ScrubberGeometry.position(of: 3, duration: nil, width: 600) == nil)
        #expect(ScrubberGeometry.position(of: 3, duration: 0, width: 600) == nil)
    }

    @Test func aSpanNeverLeavesTheBar() throws {
        let inside = try #require(ScrubberGeometry.span(from: 30, to: 90, duration: 120, width: 600))
        #expect(inside.x == 150 && inside.width == 300)
        // A range that reaches past the end, or starts before zero, is cut at the bar's ends.
        let past = try #require(ScrubberGeometry.span(from: 100, to: 500, duration: 120, width: 600))
        #expect(past.x == 500 && past.x + past.width == 600)
        let before = try #require(ScrubberGeometry.span(from: -40, to: 60, duration: 120, width: 600))
        #expect(before.x == 0 && before.width == 300)
        #expect(ScrubberGeometry.span(from: 200, to: 300, duration: 120, width: 600) == nil)
        #expect(ScrubberGeometry.span(from: 60, to: 60, duration: 120, width: 600) == nil)
        #expect(ScrubberGeometry.span(from: 10, to: .nan, duration: 120, width: 600) == nil)
    }

    @Test func aMarkerOutsideTheDurationIsNotDrawn() {
        #expect(ScrubberGeometry.position(of: 60, duration: 120, width: 600) == 300)
        #expect(ScrubberGeometry.position(of: 0, duration: 120, width: 600) == 0)
        #expect(ScrubberGeometry.position(of: 121, duration: 120, width: 600) == nil)
        #expect(ScrubberGeometry.position(of: -1, duration: 120, width: 600) == nil)
    }
}
