import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Flayer

@Suite("Timeline: what the series skips by itself")
struct ScrubberSkipRangesTests {
    private let markers = VodSkipPoints(introEnd: 90, outroStart: 1300, middle: [VodMarkerInterval(start: 400, end: 460)])

    private func spans(_ markers: VodSkipPoints?, duration: Double? = 1400, playerTime: (Double) -> Double = { $0 }) -> [ScrubberSkipSpan] {
        ScrubberSkipRanges.spans(markers: markers, sourceDuration: duration, playerTime: playerTime)
    }

    @Test func theThreeKindsComeInTimelineOrder() {
        #expect(spans(markers) == [ScrubberSkipSpan(kind: .intro, start: 0, end: 90), ScrubberSkipSpan(kind: .middle, start: 400, end: 460),
                                   ScrubberSkipSpan(kind: .outro, start: 1300, end: 1400)])
    }

    @Test func sourceTimeIsTurnedIntoPlayerTimeThroughTheRendition() {
        // The ad rules cut 30 s before second 200: everything after it moves 30 s earlier.
        let shifted = spans(markers) { $0 > 200 ? $0 - 30 : $0 }
        #expect(shifted == [ScrubberSkipSpan(kind: .intro, start: 0, end: 90), ScrubberSkipSpan(kind: .middle, start: 370, end: 430),
                            ScrubberSkipSpan(kind: .outro, start: 1270, end: 1370)])
    }

    @Test func aSpanThatCollapsesInThePlayersTimeIsDropped() {
        #expect(spans(VodSkipPoints(introEnd: 90)) { _ in 5 }.isEmpty)
    }

    @Test func nothingWithoutMarkersOrADuration() {
        #expect(spans(nil).isEmpty && spans(VodSkipPoints()).isEmpty)
        #expect(spans(markers, duration: nil).isEmpty && spans(markers, duration: 0).isEmpty && spans(markers, duration: .infinity).isEmpty)
    }

    @Test func anIntroThatReachesTheEndOfTheEpisodeIsNotDrawn() {
        #expect(spans(VodSkipPoints(introEnd: 1400)).isEmpty, "the backend never skips all of an episode")
        #expect(spans(VodSkipPoints(introEnd: 1500)).isEmpty)
        #expect(spans(VodSkipPoints(introEnd: 1399)).count == 1)
    }

    @Test func anOutroOrASegmentThatDoesNotFitTheEpisodeIsNotDrawn() {
        #expect(spans(VodSkipPoints(outroStart: 1400)).isEmpty && spans(VodSkipPoints(outroStart: 1500)).isEmpty)
        #expect(spans(VodSkipPoints(middle: [VodMarkerInterval(start: 1390, end: 1450)])).isEmpty)
        #expect(spans(VodSkipPoints(middle: [VodMarkerInterval(start: 1390, end: 1400)])).count == 1)
    }

    @Test func theLabelCountsTheStartAndNotTheEnd() {
        let list = spans(markers)
        #expect(ScrubberSkipRanges.label(at: 0, spans: list) == FL("片头（自动跳过）"))
        #expect(ScrubberSkipRanges.label(at: 89.9, spans: list) == FL("片头（自动跳过）"))
        #expect(ScrubberSkipRanges.label(at: 90, spans: list) == nil)
        #expect(ScrubberSkipRanges.label(at: 400, spans: list) == FL("片中段（自动跳过）"))
        #expect(ScrubberSkipRanges.label(at: 460, spans: list) == nil)
        #expect(ScrubberSkipRanges.label(at: 1300, spans: list) == FL("片尾（自动跳过）"))
        #expect(ScrubberSkipRanges.label(at: 1399.9, spans: list) == FL("片尾（自动跳过）"))
        #expect(ScrubberSkipRanges.label(at: 1400, spans: list) == nil)
        #expect(ScrubberSkipRanges.label(at: 100, spans: []) == nil)
    }

    @Test @MainActor func bothSkipWordsFitTheirActualTimeLineInAllNineTables() throws {
        let languages = FlayerL10n.Language.allCases.filter { !$0.usesSourceText }
        #expect(languages.count == 9)
        let samples = spans(VodSkipPoints(introEnd: 95, outroStart: 2610), duration: 2760)
        for language in languages {
            try FlayerL10n.$override.withValue(language) {
                for (time, key) in [(30.0, "片头（自动跳过）"), (2730.0, "片尾（自动跳过）")] { // l10n-ignore
                    let translated = try #require(FlayerL10n.translation(of: key, in: language))
                    let label = try #require(ScrubberSkipRanges.label(at: time, spans: samples))
                    #expect(label == translated && !label.isEmpty)
                    let line = ScrubberPreviewTimeLine(time: time, label: label).environment(\.flayerTextScale, 1)
                    let host = NSHostingView(rootView: line.fixedSize().flayerTextScaleRoot().flayerHostedRoot())
                    let ideal = host.fittingSize.width
                    let bounds = CGRect(x: -20, y: 0, width: 640, height: 400)
                    let layout = ScrubberHoverCardLayout(fraction: time / 2760, trackWidth: 600, window: bounds, hasSkipLabel: true)
                    let width = layout.width(ideal: ideal)
                    let x = layout.origin(cardWidth: width)
                    #expect(ideal > 0 && ideal <= width && width <= 260, "\(language.rawValue) \(label): \(ideal) → \(width)")
                    #expect(x >= bounds.minX && x + width <= bounds.maxX)
                    if language == .de { #expect(width > FlayerMetrics.scrubPreviewWidth) }
                }
            }
        }
    }

    @Test func theWiderCardNeverExtendsBeyondAnOffCentreWindow() {
        for anchor in [CGFloat(-230), -10] {
            let window = CGRect(x: anchor, y: 0, width: 320, height: 240)
            let layout = ScrubberHoverCardLayout(fraction: 1, trackWidth: 64, window: window, hasSkipLabel: true)
            let width = layout.width(ideal: 400)
            #expect(width == 260)
            let left = layout.origin(cardWidth: width)
            #expect(left >= window.minX && left + width <= window.maxX)
        }
        let unlabelled = ScrubberHoverCardLayout(fraction: 0, trackWidth: 720, window: nil, hasSkipLabel: false)
        #expect(unlabelled.width(ideal: 500) == 180)
        let narrow = ScrubberHoverCardLayout(fraction: 0, trackWidth: 64, window: CGRect(x: -8, y: 0, width: 150, height: 100), hasSkipLabel: true)
        #expect(narrow.width(ideal: 300) == 150 && narrow.origin(cardWidth: 150) == -8)
    }

    @Test func theKindsAreNamedInOrderForVoiceOver() {
        #expect(ScrubberSkipRanges.kindNames(spans: spans(markers)) == [FL("片头"), FL("片中段"), FL("片尾")])
        #expect(ScrubberSkipRanges.kindNames(spans: []).isEmpty)
    }
}
