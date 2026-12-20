import Foundation
import Testing
@testable import Flayer

@Suite("Live badge: what it says")
struct LiveBadgeRulesTests {
    @Test func onlyAnActivelyDelayedStreamHasANeutralTrackAndReturnSymbol() {
        for paused in [false, true] {
            for returning in [false, true] {
                for behind in [false, true] {
                    let state = LiveBadgeRules.presentation(paused: paused, behind: behind, returning: returning, reconnecting: false)
                    let delayed = behind && !paused && !returning
                    #expect(state.isBehind == delayed)
                    #expect(state.returnSymbol == (delayed ? "dot.radiowaves.left.and.right" : nil))
                    #expect(state.canPulse == !delayed)
                    #expect(state.dotOpacity == 1)
                }
            }
        }
    }

    @Test func reconnectingDimsAndStopsTheDotWithoutChangingTheWords() {
        for paused in [false, true] {
            for returning in [false, true] {
                for behind in [false, true] {
                    let state = LiveBadgeRules.presentation(paused: paused, behind: behind, returning: returning, reconnecting: true)
                    #expect(state.title == LiveBadgeRules.title(paused: paused, behind: behind, returning: returning))
                    #expect(!state.canPulse && state.dotOpacity > 0 && state.dotOpacity < 1)
                }
            }
        }
    }

    @Test func returningWinsOverEverything() {
        for paused in [false, true] {
            for behind in [false, true] {
                #expect(LiveBadgeRules.title(paused: paused, behind: behind, returning: true) == FL("正在回到直播…"))
            }
        }
    }

    @Test func pausedComesBeforeBehind() {
        #expect(LiveBadgeRules.title(paused: true, behind: true, returning: false) == FL("回到直播"))
        #expect(LiveBadgeRules.title(paused: true, behind: false, returning: false) == FL("回到直播"))
    }

    @Test func behindTheEdgeWhilePlayingSaysSo() {
        #expect(LiveBadgeRules.title(paused: false, behind: true, returning: false) == FL("落后直播"))
    }

    @Test func otherwiseItIsLive() {
        #expect(LiveBadgeRules.title(paused: false, behind: false, returning: false) == FL("直播中"))
    }

    @Test func theFourTitlesDiffer() {
        let titles = [(true, true, true), (true, false, false), (false, true, false), (false, false, false)].map {
            LiveBadgeRules.title(paused: $0.0, behind: $0.1, returning: $0.2)
        }
        #expect(Set(titles).count == 4)
    }
}
