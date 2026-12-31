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
        #expect(FlayerLaunchMoment.totalDuration == 1.3)
        #expect(FlayerLaunchMoment.frame(at: 0) == .start)
        #expect(FlayerLaunchMoment.frame(at: FlayerLaunchMoment.totalDuration) == .end)
        let mid = FlayerLaunchMoment.frame(at: 0.4)
        #expect(mid.draw > 0.5 && mid.draw < 1 && mid.word > 0 && mid.word < 1 && mid.fly == 0 && mid.sharp == 0 && mid.sidebar == 0 && mid.content == 0)
        let late = FlayerLaunchMoment.frame(at: 0.95)
        #expect(late.draw == 1 && late.word == 1 && late.fly > 0.5 && late.fly < 1 && late.sidebar > late.content && late.content > 0)
        #expect(FlayerLaunchMoment.frame(atProgress: 0.5) == FlayerLaunchMoment.frame(at: 0.65))
    }

    /// The ribbon is drawn from nothing in the middle of the window, at 3.5 times the size it has in the sidebar, and is whole before it leaves.
    @Test func theMarkSettlesInWithTheSameTimeline() {
        #expect(FlayerLaunchMoment.Frame.start.draw == 0 && FlayerLaunchMoment.Frame.end.draw == 1)
        #expect(FlayerLaunchMoment.Frame.start.scale() == 3.5 && FlayerLaunchMoment.Frame.end.scale() == 1)
        #expect(abs(FlayerLaunchMoment.frame(at: 0.28).draw - 0.5) < 1e-9)
        let drawn = FlayerLaunchMoment.frame(at: 0.55), landed = FlayerLaunchMoment.frame(at: 1.081)
        #expect(drawn.draw == 1 && drawn.word < 1 && drawn.fly == 0 && drawn.scale() == 3.5)
        #expect(landed.fly == 1 && landed.scale() == 1 && landed.sidebar < 1)
        #expect(abs(FlayerLaunchMoment.frame(at: 0.85).scale() - 2.25) < 1e-9, "half of the way, half of the size")
    }
}
