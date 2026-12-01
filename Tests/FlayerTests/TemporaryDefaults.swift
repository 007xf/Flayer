import Foundation
@testable import Flayer

/// The one way a test gets a preferences store. Nothing a test writes here is persisted: the store lives in process
/// memory, so no `cfprefsd` domain is created and no `flayer.*.plist` ever appears in `~/Library/Preferences`.
///
/// A test that really needs a store to survive two separate `UserDefaults` objects (a relaunch) must keep a named
/// suite, remove it with `FlayerIsolatedDefaults.removeDomain`, and be listed in `TestDefaultsGuardTests.suiteExceptions`.
enum TemporaryDefaults {
    @MainActor static func make() -> FlayerInMemoryDefaults { FlayerInMemoryDefaults() }
}
