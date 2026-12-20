import Foundation
import Testing
@testable import Flayer

@Suite("Skip points: kind, marks and the menu state")
@MainActor struct VodSkipRulesTests {
    private let full = VodSkipPoints(introEnd: 90, outroStart: 1300, middle: [VodMarkerInterval(start: 400, end: 460)])

    // MARK: kind

    @Test func aTerminalSkipOrOneFromInsideTheOutroIsTheOutro() {
        #expect(VodSkipRules.kind(from: 10, to: 1400, isTerminal: true, markers: VodSkipPoints(), sourceDuration: 1400) == .outro)
        #expect(VodSkipRules.kind(from: 1300, to: 1400, isTerminal: false, markers: full, sourceDuration: 1400) == .outro)
        #expect(VodSkipRules.kind(from: 1350, to: 1400, isTerminal: false, markers: full, sourceDuration: 1400) == .outro)
    }

    @Test func aSkipThatLandsOnTheIntroEndFromBeforeItIsTheIntro() {
        #expect(VodSkipRules.kind(from: 0, to: 90, isTerminal: false, markers: full, sourceDuration: 1400) == .intro)
        #expect(VodSkipRules.kind(from: 12, to: 90.4, isTerminal: false, markers: full, sourceDuration: 1400) == .intro, "half a second of tolerance")
        #expect(VodSkipRules.kind(from: 0, to: 90.5, isTerminal: false, markers: full, sourceDuration: 1400) == .midroll)
        #expect(VodSkipRules.kind(from: 95, to: 90, isTerminal: false, markers: full, sourceDuration: 1400) == .midroll, "not from before the intro's end")
    }

    @Test func everythingElseIsAMidrollSegmentAndNoMarkersMeansMidroll() {
        #expect(VodSkipRules.kind(from: 400, to: 460, isTerminal: false, markers: full, sourceDuration: 1400) == .midroll)
        #expect(VodSkipRules.kind(from: 0, to: 90, isTerminal: false, markers: VodSkipPoints(), sourceDuration: nil) == .midroll)
    }

    // MARK: apply

    private func write(_ result: Result<VodSkipRuleOutcome, VodSkipRuleError>) -> VodSkipPoints? {
        if case .success(.write(let points)) = result { return points }
        return nil
    }

    private func failure(_ result: Result<VodSkipRuleOutcome, VodSkipRuleError>) -> VodSkipRuleError? {
        if case .failure(let error) = result { return error }
        return nil
    }

    @Test func theIntroEndIsWrittenBeforeTheOutroAndEveryMidroll() {
        let others = VodSkipPoints(outroStart: 1300, middle: [VodMarkerInterval(start: 400, end: 460)])
        #expect(write(VodSkipRules.apply(.introEnd, at: 90, to: others, draft: nil, canMark: true))?.introEnd == 90)
        #expect(write(VodSkipRules.apply(.introEnd, at: 400, to: others, draft: nil, canMark: true))?.introEnd == 400, "up to the first segment's start")
        #expect(failure(VodSkipRules.apply(.introEnd, at: 401, to: others, draft: nil, canMark: true)) == .introAfterOthers)
        #expect(failure(VodSkipRules.apply(.introEnd, at: 1300, to: VodSkipPoints(outroStart: 1300), draft: nil, canMark: true)) == .introAfterOthers)
        #expect(failure(VodSkipRules.apply(.introEnd, at: 0, to: VodSkipPoints(), draft: nil, canMark: true)) == .introAfterOthers, "an intro of no length")
    }

    @Test func theOutroStartIsWrittenAfterTheIntroAndEveryMidroll() {
        let others = VodSkipPoints(introEnd: 90, middle: [VodMarkerInterval(start: 400, end: 460)])
        #expect(write(VodSkipRules.apply(.outroStart, at: 1300, to: others, draft: nil, canMark: true))?.outroStart == 1300)
        #expect(write(VodSkipRules.apply(.outroStart, at: 460, to: others, draft: nil, canMark: true))?.outroStart == 460, "from the last segment's end")
        #expect(failure(VodSkipRules.apply(.outroStart, at: 459, to: others, draft: nil, canMark: true)) == .outroBeforeOthers)
        #expect(failure(VodSkipRules.apply(.outroStart, at: 90, to: VodSkipPoints(introEnd: 90), draft: nil, canMark: true)) == .outroBeforeOthers)
    }

    @Test func aMidrollStartOnlyOpensADraft() {
        let result = VodSkipRules.apply(.midrollStart, at: 400, to: VodSkipPoints(introEnd: 90, outroStart: 1300), draft: nil, canMark: true)
        #expect(result == .success(.draft(start: 400)))
        #expect(VodSkipRules.apply(.midrollStart, at: 90, to: VodSkipPoints(introEnd: 90), draft: nil, canMark: true) == .success(.draft(start: 90)), "the intro's end is allowed")
        #expect(failure(VodSkipRules.apply(.midrollStart, at: 50, to: VodSkipPoints(introEnd: 90), draft: nil, canMark: true)) == .midrollInsideOther, "inside the intro")
        #expect(failure(VodSkipRules.apply(.midrollStart, at: 1300, to: VodSkipPoints(outroStart: 1300), draft: nil, canMark: true)) == .midrollInsideOther, "inside the outro")
        #expect(failure(VodSkipRules.apply(.midrollStart, at: 430, to: full, draft: nil, canMark: true)) == .midrollInsideOther, "inside a segment")
        #expect(failure(VodSkipRules.apply(.midrollStart, at: 400, to: full, draft: nil, canMark: true)) == .midrollInsideOther, "a segment's start is inside it")
        #expect(VodSkipRules.apply(.midrollStart, at: 460, to: full, draft: nil, canMark: true) == .success(.draft(start: 460)), "a segment's end is not")
    }

    @Test func aMidrollEndNeedsTheDraftAndCompletesTheSegment() {
        let base = VodSkipPoints(introEnd: 90, outroStart: 1300)
        let written = write(VodSkipRules.apply(.midrollEnd, at: 460, to: base, draft: 400, canMark: true))
        #expect(written?.middle == [VodMarkerInterval(start: 400, end: 460)] && written?.introEnd == 90 && written?.outroStart == 1300)
        #expect(failure(VodSkipRules.apply(.midrollEnd, at: 460, to: base, draft: nil, canMark: true)) == .midrollEndBeforeStart, "no start was marked")
        #expect(failure(VodSkipRules.apply(.midrollEnd, at: 400, to: base, draft: 400, canMark: true)) == .midrollEndBeforeStart)
        #expect(failure(VodSkipRules.apply(.midrollEnd, at: 300, to: base, draft: 400, canMark: true)) == .midrollEndBeforeStart)
        #expect(failure(VodSkipRules.apply(.midrollEnd, at: 1301, to: base, draft: 1200, canMark: true)) == .midrollInsideOther, "past the outro's start")
        #expect(write(VodSkipRules.apply(.midrollEnd, at: 1300, to: base, draft: 1200, canMark: true)) != nil, "up to the outro's start")
        #expect(failure(VodSkipRules.apply(.midrollEnd, at: 500, to: full, draft: 450, canMark: true)) == .midrollInsideOther, "overlapping an existing segment")
        #expect(failure(VodSkipRules.apply(.midrollEnd, at: 500, to: full, draft: 300, canMark: true)) == .midrollInsideOther, "swallowing an existing segment")
    }

    @Test func newSegmentsAreKeptInOrder() {
        let after = write(VodSkipRules.apply(.midrollEnd, at: 300, to: full, draft: 200, canMark: true))
        #expect(after?.middle.map(\.start) == [200, 400])
    }

    @Test func atMostSixtyFourSegments() {
        let many = VodSkipPoints(middle: (0..<64).map { VodMarkerInterval(start: Double($0) * 10 + 1, end: Double($0) * 10 + 5) })
        #expect(failure(VodSkipRules.apply(.midrollStart, at: 1000, to: many, draft: nil, canMark: true)) == .midrollLimit)
        #expect(failure(VodSkipRules.apply(.midrollEnd, at: 1010, to: many, draft: 1000, canMark: true)) == .midrollLimit)
        let fewer = VodSkipPoints(middle: Array(many.middle.dropLast()))
        #expect(write(VodSkipRules.apply(.midrollEnd, at: 1010, to: fewer, draft: 1000, canMark: true))?.middle.count == 64)
    }

    @Test func nothingIsMarkedWhenThePlayerCannotSeek() {
        for mark in [VodSkipMark.introEnd, .outroStart, .midrollStart, .midrollEnd] {
            #expect(failure(VodSkipRules.apply(mark, at: 100, to: VodSkipPoints(), draft: 50, canMark: false)) == .notSeekable)
        }
    }

    @Test func whatTheRulesWriteIsWhatTheStoreAccepts() throws {
        let profiles = VodPlaybackProfiles(databaseURL: nil, enabled: { _ in true })
        var points = VodSkipPoints()
        for (mark, at, draft) in [(VodSkipMark.introEnd, 90.0, Double?.none), (.outroStart, 1300, nil), (.midrollEnd, 460, 400)] {
            points = try #require(write(VodSkipRules.apply(mark, at: at, to: points, draft: draft, canMark: true)))
            try profiles.setMarkers(points, for: "3f9a1c7e5b2d4086")
        }
        #expect(try profiles.markers(for: "3f9a1c7e5b2d4086") == full)
    }

    // MARK: menu state

    private func state(present: Bool = true, midroll: Bool = true, ready: Bool = true, seek: Bool = true, duration: Bool = true, key: String? = "k",
                       episode: Int = 5, markers: VodSkipPoints? = nil, unreadable: Bool = false, draft: Double? = nil) -> VodSkipMenuState {
        VodSkipRules.menuState(isPresent: present, showsMidroll: midroll, stageReady: ready, canSeek: seek, hasDuration: duration, titleKey: key,
                               episodeNumber: episode, markers: markers, markersUnreadable: unreadable, draft: draft)
    }

    @Test func theSwitchesDecideWhatIsPresent() {
        #expect(state().isPresent && state().showsMidroll)
        #expect(!state(present: false).isPresent)
        #expect(!state(midroll: false).showsMidroll && state(midroll: false).isPresent)
    }

    @Test func marksNeedAReadyPlayerThatSeeksWithADurationAndReadableMarkers() {
        #expect(state().canMark)
        #expect(!state(ready: false).canMark && !state(seek: false).canMark && !state(duration: false).canMark)
        #expect(!state(key: nil).canMark && !state(unreadable: true).canMark)
    }

    @Test func endingASegmentNeedsADraftAndAMarkablePlayer() {
        #expect(!state().canEndMidroll)
        #expect(state(draft: 400).canEndMidroll)
        #expect(!state(seek: false, draft: 400).canEndMidroll)
    }

    @Test func clearingNeedsPointsAndAFilmSaysFilm() {
        #expect(!state().hasPoints && !state(markers: VodSkipPoints()).hasPoints)
        #expect(state(markers: VodSkipPoints(introEnd: 5)).hasPoints && state(markers: VodSkipPoints(outroStart: 5)).hasPoints)
        #expect(state(markers: VodSkipPoints(middle: [VodMarkerInterval(start: 1, end: 2)])).hasPoints)
        let series = state(), film = state(episode: 0)
        #expect(!series.isFilm && series.manageTitle == FL("管理本剧跳过点…") && series.clearTitle == FL("清除本剧跳过点"))
        #expect(film.isFilm && film.manageTitle == FL("管理本片跳过点…") && film.clearTitle == FL("清除本片跳过点"))
    }

    @Test func theTextsOfASkipAndItsUndo() {
        #expect(VodSkipRules.skippedText(.intro) == FL("已跳过片头") && VodSkipRules.skippedText(.outro) == FL("已跳过片尾"))
        #expect(VodSkipRules.skippedText(.midroll) == FL("已跳过片中段"))
        #expect(VodSkipRules.undoTitle(.intro) == FL("撤销跳过片头") && VodSkipRules.undoTitle(.outro) == FL("撤销跳过片尾"))
        #expect(VodSkipRules.undoTitle(.midroll) == FL("撤销跳过片中段"))
        let errors: [VodSkipRuleError] = [.introAfterOthers, .outroBeforeOthers, .midrollInsideOther, .midrollEndBeforeStart, .midrollLimit, .notSeekable]
        #expect(Set(errors.map(VodSkipRules.message)).count == errors.count)
    }
}
