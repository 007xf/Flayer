import Foundation
import Testing
@testable import Flayer

@Suite("Flayer launch moment")
struct FlayerLaunchMomentTests {
    @Test func playsOnAPlainLaunch() {
        #expect(FlayerLaunchMoment.decide(.init()) == .play)
    }

    @Test func skipsEveryOtherCase() {
        #expect(FlayerLaunchMoment.decide(.init(alreadyDecided: true)) == .skip(.alreadyDecided))
        #expect(FlayerLaunchMoment.decide(.init(launchCarriesItems: true)) == .skip(.carriesItems))
        #expect(FlayerLaunchMoment.decide(.init(hasMedia: true)) == .skip(.mediaLoaded))
        #expect(FlayerLaunchMoment.decide(.init(isReopen: true)) == .skip(.reopen))
        #expect(FlayerLaunchMoment.decide(.init(reduceMotion: true)) == .skip(.reduceMotion))
        #expect(FlayerLaunchMoment.decide(.init(isAutomation: true)) == .skip(.automation))
    }

    @Test func launchItemsAreRecognised() {
        let none = LaunchOptions()
        #expect(!FlayerLaunchMoment.launchCarriesItems(options: none, pendingURLs: [], reopensLastFile: false))
        #expect(FlayerLaunchMoment.launchCarriesItems(options: none, pendingURLs: [URL(fileURLWithPath: "/tmp/a.mp4")], reopensLastFile: false))
        #expect(FlayerLaunchMoment.launchCarriesItems(options: none, pendingURLs: [], reopensLastFile: true))
        var files = LaunchOptions()
        files.directItems = [URL(fileURLWithPath: "/tmp/a.mp4")]
        #expect(FlayerLaunchMoment.launchCarriesItems(options: files, pendingURLs: [], reopensLastFile: false))
    }

    @Test func timelineRunsFromCoverToContent() {
        #expect(FlayerLaunchMoment.frame(at: 0) == .start)
        #expect(FlayerLaunchMoment.frame(at: FlayerLaunchMoment.totalDuration) == .end)
        let mid = FlayerLaunchMoment.frame(at: 0.4)
        #expect(mid.mark > 0.5 && mid.mark < 1 && mid.cover == 1 && mid.wordmark == 0)
    }

    /// The mark fades and scales in (0.96 to 1) over the same curve that used to stroke it; the vector fallback draws the same fraction.
    @Test func theMarkSettlesInWithTheSameTimeline() {
        #expect(FlayerLaunchMoment.Frame.start.mark == 0 && FlayerLaunchMoment.Frame.end.mark == 1)
        #expect(FlayerMetrics.launchMarkStartScale == 0.96)
        #expect(FlayerLaunchMoment.drawDuration == FlayerMotion.launchDraw.seconds)
        let settled = FlayerLaunchMoment.frame(at: FlayerLaunchMoment.drawDuration)
        #expect(settled.mark == 1 && settled.wordmark < 1)
    }
}
