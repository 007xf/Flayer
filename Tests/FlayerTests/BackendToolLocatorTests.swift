import Foundation
import Testing
@testable import Flayer
struct BackendToolLocatorTests {
    @Test func bundleIsolationRejectsAnExplicitExternalOverride() {
        let normal = BackendToolLocator.executable("true", configuredPath: "/usr/bin/true", environment: ["PATH":""])
        #expect(normal?.path == "/usr/bin/true")
        let isolated = BackendToolLocator.executable("true", configuredPath: "/usr/bin/true", environment: ["PATH":"/usr/bin", "FLAYER_BUNDLED_DEPENDENCIES_ONLY":"1"])
        #expect(isolated == nil || isolated!.resolvingSymlinksInPath().path.hasPrefix(Bundle.main.bundleURL.resolvingSymlinksInPath().path + "/"))
        #expect(isolated?.path != "/usr/bin/true")
    }
    @Test func namesAndRelativeOverridesCannotResolveFromWorkingDirectory() {
        #expect(BackendToolLocator.executable("../true", configuredPath: "/usr/bin/true") == nil)
        #expect(BackendToolLocator.executable("flayer-nonexistent-tool", configuredPath: "./tool", environment:["PATH":".:relative"]) == nil)
    }
}
