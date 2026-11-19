import Foundation
import Testing
@testable import Flayer

/// No panel or window is opened here: the routers are driven with counting closures on a
/// private notification center. The real panels are not exercised.
@MainActor
@Suite("Open command routing")
struct OpenMediaRouterTests {
    private final class Counts { var openFlayer = 0, openClassic = 0, settingsFlayer = 0, settingsClassic = 0 }

    /// Both routers installed as the application installs them, for one launch mode.
    private func install(arguments: [String], counts: Counts, center: NotificationCenter) -> [NSObjectProtocol] {
        let open = OpenMediaRouter(kind: .forLaunch(arguments: arguments),
                                   showFlayer: { counts.openFlayer += 1 }, showClassic: { counts.openClassic += 1 })
        let settings = SettingsWindowRouter(kind: .forLaunch(arguments: arguments),
                                            showFlayer: { counts.settingsFlayer += 1 }, showClassic: { counts.settingsClassic += 1 })
        return [open.install(center: center), settings.install(center: center)]
    }

    @Test func commandsMapToTheirWindowRequest() {
        #expect(CommandWindowRequest.forCommand(.open) == .openMedia)
        #expect(CommandWindowRequest.forCommand(.options) == .settings)
        #expect(CommandWindowRequest.forCommand(.playPause) == nil)
        #expect(CommandWindowRequest.openMedia.notificationName != CommandWindowRequest.settings.notificationName)
    }

    @Test func launchModeChoosesTheDialogKind() {
        #expect(OpenMediaDialogKind.forLaunch(arguments: []) == .flayer)
        #expect(OpenMediaDialogKind.forLaunch(arguments: ["movie.mkv", "/new"]) == .flayer)
        #expect(OpenMediaDialogKind.forLaunch(arguments: ["--classic-ui"]) == .classic)
    }

    @Test func openRequestReachesOnlyTheOpenRouteInBothLaunchModes() {
        for (arguments, flayer, classic) in [([String](), 1, 0), (["--classic-ui"], 0, 1)] {
            let center = NotificationCenter()
            let counts = Counts()
            let observers = install(arguments: arguments, counts: counts, center: center)
            CommandWindowRequest.forCommand(.open)?.post(center: center)
            observers.forEach(center.removeObserver)
            #expect(counts.openFlayer == flayer && counts.openClassic == classic)
            #expect(counts.settingsFlayer == 0 && counts.settingsClassic == 0)
        }
    }

    @Test func optionsRequestStillReachesOnlyTheSettingsRoute() {
        for (arguments, flayer, classic) in [([String](), 1, 0), (["--classic-ui"], 0, 1)] {
            let center = NotificationCenter()
            let counts = Counts()
            let observers = install(arguments: arguments, counts: counts, center: center)
            CommandWindowRequest.forCommand(.options)?.post(center: center)
            observers.forEach(center.removeObserver)
            #expect(counts.settingsFlayer == flayer && counts.settingsClassic == classic)
            #expect(counts.openFlayer == 0 && counts.openClassic == 0)
        }
    }

    @Test func openRequestFromABackgroundThreadIsHandledOnTheMainActor() async {
        let center = NotificationCenter()
        let counts = Counts()
        let observers = install(arguments: [], counts: counts, center: center)
        await Task.detached { CommandWindowRequest.openMedia.post(center: center) }.value
        await MainActor.run {}
        observers.forEach(center.removeObserver)
        #expect(counts.openFlayer == 1 && counts.openClassic == 0 && counts.settingsFlayer == 0)
    }
}
