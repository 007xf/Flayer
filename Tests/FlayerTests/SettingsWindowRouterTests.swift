import Foundation
import Testing
@testable import Flayer

/// No window is opened here: the router is driven with counting closures on a private
/// notification center. The real windows are not exercised.
@MainActor
@Suite("Settings window routing")
struct SettingsWindowRouterTests {
    private final class Counts { var flayer = 0, classic = 0 }

    private func router(_ kind: SettingsWindowKind, _ counts: Counts) -> SettingsWindowRouter {
        SettingsWindowRouter(kind: kind, showFlayer: { counts.flayer += 1 }, showClassic: { counts.classic += 1 })
    }

    @Test func launchModeChoosesTheWindowKind() {
        #expect(SettingsWindowKind.forLaunch(arguments: []) == .flayer)
        #expect(SettingsWindowKind.forLaunch(arguments: ["movie.mkv", "/new"]) == .flayer)
        #expect(SettingsWindowKind.forLaunch(arguments: ["--classic-ui"]) == .classic)
        #expect(SettingsWindowKind.forLaunch(arguments: ["movie.mkv", "--classic-ui"]) == .classic)
    }

    @Test func currentInterfaceOpensOnlyTheFlayerWindow() {
        let counts = Counts()
        router(.flayer, counts).handle()
        #expect(counts.flayer == 1 && counts.classic == 0)
    }

    @Test func classicInterfaceOpensOnlyTheLegacyWindow() {
        let counts = Counts()
        router(.classic, counts).handle()
        #expect(counts.flayer == 0 && counts.classic == 1)
    }

    @Test func notificationRouteFollowsTheLaunchMode() {
        for (kind, flayer, classic) in [(SettingsWindowKind.flayer, 2, 0), (.classic, 0, 2)] {
            let center = NotificationCenter()
            let counts = Counts()
            let observer = router(kind, counts).install(center: center)
            center.post(name: .flayerShowSettings, object: nil)
            center.post(name: .flayerShowSettings, object: nil)
            center.post(name: Notification.Name("unrelated"), object: nil)
            center.removeObserver(observer)
            center.post(name: .flayerShowSettings, object: nil)
            #expect(counts.flayer == flayer && counts.classic == classic)
        }
    }

    @Test func notificationFromABackgroundThreadIsHandledOnTheMainActor() async {
        let center = NotificationCenter()
        let counts = Counts()
        let observer = router(.flayer, counts).install(center: center)
        await Task.detached { center.post(name: .flayerShowSettings, object: nil) }.value
        await MainActor.run {}  // main-actor jobs run in order: the routed handler has run
        center.removeObserver(observer)
        #expect(counts.flayer == 1 && counts.classic == 0)
    }
}
