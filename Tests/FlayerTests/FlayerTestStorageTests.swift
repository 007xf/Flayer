import Foundation
import Testing
@testable import Flayer

@Suite(.serialized) @MainActor struct FlayerTestStorageTests {
    @Test func testProcessDefaultsAndInjectedLibraryStayInScratchStorage() throws {
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent("Flayer-test-storage-" + UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: scratch) }
        #expect(FlayerStorageLocations.isTestProcess)
        let temp = fm.temporaryDirectory.resolvingSymlinksInPath().pathComponents
        #expect(FlayerStorageLocations.applicationSupport.resolvingSymlinksInPath().pathComponents.starts(with: temp))
        #expect(FlayerStorageLocations.caches.resolvingSymlinksInPath().pathComponents.starts(with: temp))
        let database = scratch.appendingPathComponent("fixture.sqlite")
        let library = MediaLibrary(databaseURL: database)
        defer { library.close() }
        #expect(library.database != nil)
        #expect(library.thumbnailsDirectory == scratch.appendingPathComponent("thumbnails", isDirectory: true))
    }

    @Test func removingAnIsolatedDefaultsPlistLeavesOtherRootsAlone() throws {
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent("Flayer-test-defaults-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scratch) }
        let root = try FlayerUITestEnvironment.prepareRoot(in: scratch.appendingPathComponent("first", isDirectory: true))
        let otherRoot = try FlayerUITestEnvironment.prepareRoot(in: scratch.appendingPathComponent("second", isDirectory: true))
        let own = FlayerUITestEnvironment.suiteName(for: root)
        let other = FlayerUITestEnvironment.suiteName(for: otherRoot)
        let ownFile = scratch.appendingPathComponent(own + ".plist")
        let otherFile = scratch.appendingPathComponent(other + ".plist")
        let placeholder = try PropertyListEncoder().encode(["fixture": true])
        try placeholder.write(to: ownFile)
        try placeholder.write(to: otherFile)
        try FlayerUITestEnvironment.$renderRoot.withValue(root) {
            let active = try #require(FlayerUITestEnvironment.suiteName)
            #expect(active == own)
            FlayerIsolatedDefaults.removePlist(for: active, from: scratch)
        }
        #expect(!fm.fileExists(atPath: ownFile.path))
        #expect(try Data(contentsOf: otherFile) == placeholder)
    }

    @Test func anIsolatedRootRefusesProductionApplicationSupport() throws {
        let home = try #require(FlayerIsolatedDefaults.accountHome)
        let realSupport = home.appendingPathComponent("Library/Application Support/Flayer", isDirectory: true)
        #expect(throws: CocoaError.self) { try FlayerUITestEnvironment.validatedRoot(in: realSupport) }
    }

    @Test func testProcessDetectionCoversTheSwiftPMHelperAndNeverMatchesANormalLaunch() {
        let app = URL(fileURLWithPath: "/Applications/Flayer.app", isDirectory: true)
        #expect(!FlayerStorageLocations.detectsTestProcess(bundleURL: app, arguments: ["/Applications/Flayer.app/Contents/MacOS/Flayer", "/Movies/a.mkv"],
                                                      environment: [:], loadedBundleExtensions: ["app", "framework"]))
        #expect(FlayerStorageLocations.detectsTestProcess(
            bundleURL: URL(fileURLWithPath: "/Library/Developer/CommandLineTools/usr/libexec/swift/pm", isDirectory: true),
            arguments: ["/Library/Developer/CommandLineTools/usr/libexec/swift/pm/swiftpm-testing-helper", "--test-bundle-path",
                        "/work/.build/debug/FlayerPackageTests.xctest/Contents/MacOS/FlayerPackageTests"],
            environment: [:], loadedBundleExtensions: []))
        #expect(FlayerStorageLocations.detectsTestProcess(bundleURL: app, arguments: ["x"], environment: ["XCTestConfigurationFilePath": "/x"],
                                                     loadedBundleExtensions: []))
    }

    @Test func aNormalLaunchResolvesExactlyTheProductionFolders() {
        let manager = FileManager.default
        #expect(FlayerStorageLocations.isolation(uiTestRoot: nil, requested: false, isTestProcess: false,
                                                 scratch: URL(fileURLWithPath: "/unused")) == nil)
        let support = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Flayer", isDirectory: true)
        let caches = manager.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Flayer", isDirectory: true)
        #expect(FlayerStorageLocations.applicationSupport(using: manager, isolatedRoot: nil) == support)
        #expect(FlayerStorageLocations.caches(using: manager, isolatedRoot: nil) == caches)
        // A UI-test root, a test process and a requested isolation each move both folders under a root.
        let root = URL(fileURLWithPath: "/isolated", isDirectory: true)
        #expect(FlayerStorageLocations.isolation(uiTestRoot: root, requested: false, isTestProcess: false, scratch: URL(fileURLWithPath: "/s")) == root)
        #expect(FlayerStorageLocations.isolation(uiTestRoot: nil, requested: true, isTestProcess: false, scratch: URL(fileURLWithPath: "/s"))?.path == "/s")
        #expect(FlayerStorageLocations.isolation(uiTestRoot: nil, requested: false, isTestProcess: true, scratch: URL(fileURLWithPath: "/s"))?.path == "/s")
        #expect(FlayerStorageLocations.applicationSupport(using: manager, isolatedRoot: root).path == "/isolated/Library/Application Support/Flayer")
    }

    @Test func theProcessWideRenderRootReachesWorkOutsideTheRenderTask() async throws {
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent("Flayer-test-process-root-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scratch) }
        let root = try FlayerUITestEnvironment.prepareRoot(in: scratch)
        let expectedSupport = root.appendingPathComponent("Library/Application Support/Flayer", isDirectory: true).path
        let preferences = FlayerPreferencesStore(fileURL: scratch.appendingPathComponent("preferences.json"))
        FlayerUITestEnvironment.setProcessWideRoot(root)
        FlayerPreferencesStore.setProcessWideStore(preferences)
        defer { FlayerUITestEnvironment.setProcessWideRoot(nil); FlayerPreferencesStore.setProcessWideStore(nil) }
        let detached = await Task.detached { (FlayerUITestEnvironment.rootURL, FlayerStorageLocations.applicationSupport.path) }.value
        let queued = await withCheckedContinuation { (continuation: CheckedContinuation<(URL?, String, Bool), Never>) in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    continuation.resume(returning: (FlayerUITestEnvironment.rootURL, FlayerStorageLocations.applicationSupport.path,
                                                    FlayerPreferencesStore.shared === preferences))
                }
            }
        }
        let seen = (detached: detached.0, detachedSupport: detached.1, queued: queued.0, queuedSupport: queued.1, store: queued.2)
        #expect(seen.detached == root)
        #expect(seen.detachedSupport == expectedSupport)
        #expect(seen.queued == root)
        #expect(seen.queuedSupport == expectedSupport)
        #expect(seen.store)
        // The override ends with the run.
        FlayerUITestEnvironment.setProcessWideRoot(nil); FlayerPreferencesStore.setProcessWideStore(nil)
        #expect(FlayerUITestEnvironment.rootURL != root)
        #expect(FlayerPreferencesStore.shared !== preferences)
    }

    @Test func inMemoryDefaultsStaysOffDiskAndNormalLaunchUsesRealDefaults() throws {
        // Without a render or UI-test environment active, normal launches resolve no override (callers use UserDefaults.standard).
        #expect(FlayerUITestEnvironment.activeInMemoryDefaults == nil)
        #expect(FlayerUITestEnvironment.defaults == nil)

        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent("Flayer-test-inmemory-defaults-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scratch) }
        let root = try FlayerUITestEnvironment.prepareRoot(in: scratch)
        let suite = FlayerUITestEnvironment.suiteName(for: root)
        let plist = FlayerIsolatedDefaults.preferencesDirectory.appendingPathComponent(suite + ".plist")
        #expect(!fm.fileExists(atPath: plist.path))
        #expect(UserDefaults.standard.persistentDomain(forName: suite) == nil)

        let inMemory = FlayerInMemoryDefaults()
        try FlayerUITestEnvironment.$renderRoot.withValue(root) {
            try FlayerUITestEnvironment.$renderDefaults.withValue(inMemory) {
                #expect(FlayerUITestEnvironment.defaults === inMemory)
                var options = FlayerUIOptions()
                options.playbackInfoOverlay = true
                options.playlistStyle = 4
                options.save()
                let loaded = FlayerUIOptions.load()
                #expect(loaded.playbackInfoOverlay && loaded.playlistStyle == 4)
                #expect(!inMemory.isEmpty)

                // Even while the saved options are live in memory, no persistent domain or plist exists on disk.
                #expect(UserDefaults.standard.persistentDomain(forName: suite) == nil)
                #expect(!fm.fileExists(atPath: plist.path))

                inMemory.reset()
                #expect(inMemory.isEmpty)
                #expect(FlayerUIOptions.load() == FlayerUIOptions())
            }
        }
        #expect(FlayerUITestEnvironment.activeInMemoryDefaults == nil)
        #expect(FlayerUITestEnvironment.defaults == nil)
        #expect(UserDefaults.standard.persistentDomain(forName: suite) == nil)
        #expect(!fm.fileExists(atPath: plist.path))
    }

    @Test func theProcessWideRenderDefaultsReachesWorkOutsideTheRenderTask() async throws {
        let inMemory = FlayerInMemoryDefaults()
        inMemory.set("fixture-value", forKey: "probe.key")
        FlayerUITestEnvironment.setProcessWideDefaults(inMemory)
        defer { FlayerUITestEnvironment.setProcessWideDefaults(nil) }

        let detached = await Task.detached { (FlayerUITestEnvironment.defaults === inMemory, FlayerUITestEnvironment.defaults?.string(forKey: "probe.key")) }.value
        let queued = await withCheckedContinuation { (continuation: CheckedContinuation<(Bool, String?), Never>) in
            DispatchQueue.main.async {
                continuation.resume(returning: (FlayerUITestEnvironment.defaults === inMemory, FlayerUITestEnvironment.defaults?.string(forKey: "probe.key")))
            }
        }
        #expect(detached.0 && detached.1 == "fixture-value")
        #expect(queued.0 && queued.1 == "fixture-value")

        FlayerUITestEnvironment.setProcessWideDefaults(nil)
        #expect(FlayerUITestEnvironment.activeInMemoryDefaults == nil)
        #expect(FlayerUITestEnvironment.defaults == nil)
    }
}
