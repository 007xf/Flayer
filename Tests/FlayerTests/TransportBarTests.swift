import SwiftUI
import Testing
@testable import Flayer

@MainActor
@Suite("Transport bar tiers")
struct TransportBarTests {
    private typealias Control = TransportBarView.Control

    private func controls(_ width: CGFloat, queue: Int = 1, seekable: Bool = true, airPlay: Bool = false) -> [Control] {
        TransportBarView.controls(width: width, queueCount: queue, seekable: seekable, airPlayShown: airPlay)
    }

    private let medium = FlayerMetrics.transportSingleRowBreakpoint + 10
    private let full = FlayerMetrics.transportFullBreakpoint + 10
    private let compact = FlayerMetrics.transportSingleRowBreakpoint - 10

    @Test func breakpointsAndHeightsAreUnchanged() {
        #expect(FlayerMetrics.transportSingleRowBreakpoint == 528)
        #expect(FlayerMetrics.transportFullBreakpoint == 820)
        #expect(FlayerMetrics.transportHeight == 96)
        #expect(FlayerMetrics.transportRowHeight == 44)
        #expect(FlayerMetrics.transportPlayButton == 40)
        #expect(TransportBarView.Tier(width: 527) == .compact)
        #expect(TransportBarView.Tier(width: 528) == .medium)
        #expect(TransportBarView.Tier(width: 819) == .medium)
        #expect(TransportBarView.Tier(width: 820) == .full)
    }

    @Test func theWidestTierKeepsSeekButtonsAndFoldsTheRest() {
        #expect(controls(full) == [.seekBack, .play, .seekForward, .timeline, .volume, .speed, .subtitles, .fullscreen, .more])
        #expect(controls(full, queue: 3) == [.seekBack, .play, .seekForward, .next, .timeline, .volume, .speed, .subtitles, .fullscreen, .more])
    }

    @Test func theMiddleTierFoldsSeekAndNextIntoTheMenu() {
        #expect(controls(medium, queue: 3) == [.play, .timeline, .volume, .speed, .subtitles, .fullscreen, .more])
    }

    @Test func airPlayReturnsToTheBarWhenRevealed() {
        for width in [full, medium, compact] {
            let list = controls(width, airPlay: true)
            #expect(list.contains(.airPlay), "width \(width)")
            #expect(list.firstIndex(of: .airPlay)! < list.firstIndex(of: .fullscreen)!)
            #expect(!controls(width).contains(.airPlay))
        }
    }

    @Test func aLiveStreamThatCannotSeekHasNoSeekButtonsInTheWidestTier() {
        let list = controls(full, seekable: false)
        #expect(!list.contains(.seekBack) && !list.contains(.seekForward))
        #expect(list.first == .play)
    }

    @Test func theTwoRowTierIsUnchanged() {
        #expect(controls(compact, queue: 5, seekable: false) == [.seekBack, .play, .seekForward, .timeline, .volume, .speed, .subtitles, .fullscreen, .more])
    }

    @Test func everyTierEndsWithFullscreenAndTheMenu() {
        for width in [full, medium, compact] {
            #expect(controls(width).suffix(2) == [.fullscreen, .more])
            #expect(controls(width).filter { $0 == .play }.count == 1)
        }
    }

    @Test func theMenuListsEverythingThatLeftTheBarWithItsExistingTitle() {
        let wide = TransportMoreMenu.groups(showsSeek: false)
        #expect(wide == [[.previous, .next], [.audio, .effects, .airPlay, .snapshot, .inspector]])
        #expect(wide.flatMap { $0 }.last == .inspector)
        let narrow = TransportMoreMenu.groups(showsSeek: true)
        #expect(narrow == [[.previous, .next], [.seekBack, .seekForward], [.audio, .effects, .airPlay, .snapshot, .inspector]])
        let titles = Dictionary(uniqueKeysWithValues: narrow.flatMap { $0 }.map { ($0, $0.title) })
        #expect(titles[.previous] == FL("上一个") && titles[.next] == FL("下一个"))
        #expect(titles[.audio] == FL("音轨…") && titles[.effects] == FL("画面效果"))
        #expect(titles[.snapshot] == FL("截图") && titles[.inspector] == FL("检查器"))
        #expect(titles[.seekBack] == FL("后退 10 秒") && titles[.seekForward] == FL("前进 10 秒"))
    }

    @Test func everyControlThatLeftTheBarIsInTheMenuAtEveryTier() {
        // Seek buttons are in the bar (full) or in the menu (medium); the compact tier keeps them in the bar.
        let menuWide = Set(TransportMoreMenu.groups(showsSeek: false).flatMap { $0 })
        let menuMedium = Set(TransportMoreMenu.groups(showsSeek: true).flatMap { $0 })
        #expect(menuWide.isSuperset(of: [.previous, .next, .audio, .effects, .airPlay, .snapshot, .inspector]))
        #expect(menuMedium.isSuperset(of: menuWide.union([.seekBack, .seekForward])))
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
