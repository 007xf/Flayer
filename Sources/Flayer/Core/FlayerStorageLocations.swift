import CoreFoundation
import Darwin
import Foundation

enum FlayerStorageLocations {
    static let isTestProcess = detectsTestProcess(bundleURL: Bundle.main.bundleURL, arguments: CommandLine.arguments,
                                             environment: ProcessInfo.processInfo.environment,
                                             loadedBundleExtensions: Bundle.allBundles.map { $0.bundleURL.pathExtension })

    /// The decision, free of process state. `swift test` runs the Swift Testing bundle inside `swiftpm-testing-helper`,
    /// which names the bundle in `--test-bundle-path` and does not register it as a loaded bundle.
    static func detectsTestProcess(bundleURL: URL, arguments: [String], environment: [String: String],
                              loadedBundleExtensions: [String]) -> Bool {
        if bundleURL.pathExtension == "xctest" || loadedBundleExtensions.contains("xctest") { return true }
        if arguments.first?.contains(".xctest/Contents/MacOS/") == true { return true }
        if arguments.first.map({ URL(fileURLWithPath: $0).lastPathComponent }) == "swiftpm-testing-helper" { return true }
        if let index = arguments.firstIndex(of: "--test-bundle-path"), arguments.indices.contains(index + 1),
           arguments[index + 1].contains(".xctest/") { return true }
        return environment["XCTestConfigurationFilePath"] != nil || environment["XCTestBundlePath"] != nil
    }

    static var applicationSupport: URL { applicationSupport(using: .default) }
    static var caches: URL { caches(using: .default) }

    static func applicationSupport(using fileManager: FileManager) -> URL {
        applicationSupport(using: fileManager, isolatedRoot: isolatedRoot)
    }

    static func caches(using fileManager: FileManager) -> URL {
        caches(using: fileManager, isolatedRoot: isolatedRoot)
    }

    /// With no isolated root these are exactly the production folders of a normal launch.
    static func applicationSupport(using fileManager: FileManager, isolatedRoot: URL?) -> URL {
        isolatedRoot?.appendingPathComponent("Library/Application Support/Flayer", isDirectory: true)
            ?? fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
                .appendingPathComponent("Flayer", isDirectory: true)
    }

    static func caches(using fileManager: FileManager, isolatedRoot: URL?) -> URL {
        isolatedRoot?.appendingPathComponent("Library/Caches/Flayer", isDirectory: true)
            ?? fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first!
                .appendingPathComponent("Flayer", isDirectory: true)
    }

    /// The decision, free of process state: a UI-test root wins, a test process or a requested isolation gets the
    /// scratch root, and anything else (a normal launch) gets none.
    static func isolation(uiTestRoot: URL?, requested: Bool, isTestProcess: Bool, scratch: @autoclosure () -> URL) -> URL? {
        if let uiTestRoot { return uiTestRoot }
        return isTestProcess || requested ? scratch() : nil
    }

    private static var isolatedRoot: URL? {
        isolation(uiTestRoot: FlayerUITestEnvironment.rootURL, requested: FlayerUITestEnvironment.requested,
                  isTestProcess: isTestProcess, scratch: scratchLocation)
    }

    private static var scratchLocation: URL {
        _ = registerScratchCleanup
        return scratchRoot
    }

    private static let scratchRoot = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-tests-" + UUID().uuidString, isDirectory: true)
    private static let registerScratchCleanup: Void = {
        // Default stores only touch this process's folder. An injected path remains local to the fixture.
        _ = atexit { try? FileManager.default.removeItem(at: FlayerStorageLocations.scratchRoot) }
    }()
}

enum FlayerIsolatedDefaults {
    /// Preferences can resolve to the account home through cfprefsd, even with a scratch HOME.
    static let accountHome: URL? = {
        var entry = passwd()
        var result: UnsafeMutablePointer<passwd>?
        var buffer = [CChar](repeating: 0, count: 16_384)
        return buffer.withUnsafeMutableBufferPointer { bytes in
            guard let address = bytes.baseAddress,
                  getpwuid_r(getuid(), &entry, address, bytes.count, &result) == 0,
                  result != nil, let path = entry.pw_dir else { return nil }
            return URL(fileURLWithPath: String(cString: path), isDirectory: true)
        }
    }()

    static var preferencesDirectory: URL {
        (accountHome ?? FileManager.default.homeDirectoryForCurrentUser)
            .appendingPathComponent("Library/Preferences", isDirectory: true)
    }

    /// The caller owns this exact test suite. Flush the domain before unlinking the empty plist.
    static func removeDomain(_ name: String, defaults: UserDefaults = .standard) {
        guard isTestDomain(name) else { return }
        defaults.removePersistentDomain(forName: name)
        defaults.synchronize()
        CFPreferencesAppSynchronize(name as CFString)
        removePlist(for: name, from: preferencesDirectory)
    }

    static func removePlist(for name: String, from directory: URL) {
        guard isTestDomain(name) else { return }
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(name + ".plist"))
    }

    private static func isTestDomain(_ name: String) -> Bool {
        guard name.hasPrefix("flayer."), !name.contains("/") else { return false }
        let uiPrefix = "flayer.system.tests.ui."
        if name.hasPrefix(uiPrefix) {
            let hash = name.dropFirst(uiPrefix.count)
            return hash.utf8.count == 24 && hash.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
        guard let suffix = name.split(separator: ".").last else { return false }
        return UUID(uuidString: String(suffix)) != nil
    }
}
