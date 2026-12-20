import Foundation
import Testing
@testable import Flayer

/// Tests must never leave a `flayer.*.plist` in the preferences folder: nothing a test uses is persisted.
/// These tests do not look at the real preferences folder (other test runs write there at the same time);
/// they check the cause instead: no test creates a named suite, and the coordinator's fallback store is in memory.
@Suite struct TestDefaultsGuardTests {
    /// Test files that may still contain `UserDefaults(suiteName:`. Empty: every test uses `TemporaryDefaults.make()`.
    /// A test that really needs persistence across two `UserDefaults` objects is listed here with the reason.
    static let suiteExceptions: [String: String] = [:]
    /// Files that may name `FlayerIsolatedDefaults.removeDomain`: the helper's own documentation, the render-run check
    /// that cleans the render's own `flayer.system.tests.ui.*` domain, and this file.
    static let removeDomainAllowed: Set<String> = ["TemporaryDefaults.swift", "FlayerRenderUITests.swift", "TestDefaultsGuardTests.swift"]

    private static var testsFolder: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    }

    private static func sources() throws -> [(name: String, lines: [String])] {
        let folder = testsFolder
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".swift") }.sorted()
        return try names.map { ($0, try String(contentsOf: folder.appendingPathComponent($0), encoding: .utf8).components(separatedBy: "\n")) }
    }

    @Test func noTestOpensANamedSuiteOutsideTheListedExceptions() throws {
        let files = try Self.sources()
        #expect(files.count > 50, "the guard found the test sources")
        var offenders: [String] = []
        for file in files where file.name != "TestDefaultsGuardTests.swift" && file.name != "TemporaryDefaults.swift" {
            for (index, line) in file.lines.enumerated() where line.contains("UserDefaults(suiteName") {
                if Self.suiteExceptions[file.name] == nil { offenders.append("\(file.name):\(index + 1)") }
            }
        }
        #expect(offenders.isEmpty, "use TemporaryDefaults.make() instead of a named suite: \(offenders)")
    }

    // A few leak checks are allowed to inspect one synthetic suite, never to write or capture
    // the global store. Remove the *call*, not the line, so a write on that line is still caught.
    private static func forbiddenStoreLine(_ lines: [String], file: String) -> Int? {
        var source = lines.map { $0.trimmingCharacters(in: .whitespaces).hasPrefix("//") ? "" : $0 }
            .joined(separator: "\n")
        if ["FlayerRenderUITests.swift", "FlayerTestStorageTests.swift"].contains(file) {
            source = source.replacingOccurrences(of: "UserDefaults.standard.persistentDomain(forName: suite)", with: "")
        }
        let pattern = #"\bUserDefaults\s*\.\s*standard\b|\b(?:commandDefaults|userDefaults|defaults)\s*:\s*\.\s*standard\b|\bUserDefaults\s*=\s*\.\s*standard\b|\bclass\s+\w+\s*:\s*(?:Foundation\s*\.\s*)?UserDefaults\b"#
        guard let match = source.range(of: pattern, options: .regularExpression) else { return nil }
        return 1 + source[..<match.lowerBound].filter { $0 == "\n" }.count
    }

    @Test func noTestUsesGlobalPreferencesOrDefinesAPartialDefaultsDouble() throws {
        var offenders: [String] = []
        for file in try Self.sources() where file.name != "TestDefaultsGuardTests.swift" {
            if let line = Self.forbiddenStoreLine(file.lines, file: file.name) {
                offenders.append("\(file.name):\(line)")
            }
        }
        #expect(offenders.isEmpty, "use TemporaryDefaults.make(); unsafe preferences at \(offenders)")
    }

    @Test func guardRecognizesWritesShorthandMultilineAndPartialStoresButNotOtherStandardEnums() {
        let file = "FlayerRenderUITests.swift"
        let allowed = "let ok = UserDefaults.standard.persistentDomain(forName: suite)"
        #expect(Self.forbiddenStoreLine([allowed], file: file) == nil)
        #expect(Self.forbiddenStoreLine([allowed], file: "Odd.swift") == 1)
        #expect(Self.forbiddenStoreLine([allowed + "; UserDefaults.standard.set(1, forKey: key)"], file: file) == 1)
        #expect(Self.forbiddenStoreLine(["let a = ", "UserDefaults .", "standard"], file: file) == 2)
        #expect(Self.forbiddenStoreLine(["foo(commandDefaults:", " .standard)"], file: file) == 1)
        #expect(Self.forbiddenStoreLine(["let a: UserDefaults = .standard"], file: file) == 1)
        #expect(Self.forbiddenStoreLine(["class Partial: Foundation.UserDefaults {}"], file: file) == 1)
        #expect(Self.forbiddenStoreLine(["let a = FlayerTextSize.standard", "// unused: UserDefaults.standard"], file: file) == nil)
    }

    @Test func everyListedExceptionStillExistsAndStillNeedsItsSuite() throws {
        let files = try Self.sources()
        for (name, reason) in Self.suiteExceptions {
            let file = files.first { $0.name == name }
            #expect(file != nil, "\(name) is listed as an exception but no longer exists")
            #expect(file?.lines.contains { $0.contains("UserDefaults(suiteName") } == true, "\(name) no longer opens a suite: remove it from the list")
            #expect(!reason.isEmpty)
        }
    }

    @Test func noTestRemovesADomainThatNoSuiteCreated() throws {
        // A `removeDomain` call in a file that opens no suite removes nothing and (worse) hides a leak.
        var offenders: [String] = []
        for file in try Self.sources() where !Self.removeDomainAllowed.contains(file.name) {
            guard file.lines.contains(where: { $0.contains("FlayerIsolatedDefaults.removeDomain") }) else { continue }
            if Self.suiteExceptions[file.name] == nil { offenders.append(file.name) }
        }
        #expect(offenders.isEmpty, "removeDomain without a suite to remove: \(offenders)")
    }

    @MainActor @Test func theCoordinatorFallbackStoreIsInMemoryAndNothingItWritesLeavesTheProcess() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-defaults-fallback-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let keys = [FlayerSystemCommandService.defaultsKey, FlayerVideoCommandService.defaultsKey, FlayerMediaCommandService.defaultsKey]
        let standardBefore = keys.map { UserDefaults.standard.data(forKey: $0) }

        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"))
        defer { library.close() }
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")), library: library)
        let fallback = try #require(c.commandDefaultsFallback, "no commandDefaults and no history: the coordinator makes its own store")
        #expect(fallback is FlayerInMemoryDefaults)

        let system = try #require(c.commandRuntime?.systemService)
        system.update { $0.preventScreensaver = false }
        let video = try #require(c.commandRuntime?.videoService)
        video.update { $0.keepAspect = !$0.keepAspect }
        #expect(fallback.data(forKey: FlayerSystemCommandService.defaultsKey) != nil, "the services wrote into the fallback store")
        #expect(fallback.data(forKey: FlayerVideoCommandService.defaultsKey) != nil)

        #expect(keys.map { UserDefaults.standard.data(forKey: $0) } == standardBefore, "nothing reached UserDefaults.standard")
    }

    @MainActor @Test func aCoordinatorGivenItsOwnDefaultsKeepsThem() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-defaults-given-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"))
        defer { library.close() }
        let given = TemporaryDefaults.make()
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")), library: library, commandDefaults: given)
        #expect(c.commandDefaultsFallback == nil)
        try #require(c.commandRuntime?.systemService).update { $0.preventScreensaver = false }
        #expect(given.data(forKey: FlayerSystemCommandService.defaultsKey) != nil)
    }
}

/// `FlayerInMemoryDefaults` must answer like a real suite for everything the code under test uses.
@MainActor @Suite struct InMemoryDefaultsBehaviourTests {
    @Test func typedValuesRoundTripLikeARealSuite() throws {
        let d = TemporaryDefaults.make()
        d.set("text", forKey: "s"); d.set(7, forKey: "i"); d.set(2.5, forKey: "d"); d.set(true, forKey: "b"); d.set(1.5 as Float, forKey: "f")
        d.set(Data([1, 2, 3]), forKey: "data"); d.set(["a", "b"], forKey: "arr"); d.set(["k": 1], forKey: "dict")
        d.set(URL(fileURLWithPath: "/tmp/x"), forKey: "url")
        #expect(d.string(forKey: "s") == "text" && d.integer(forKey: "i") == 7 && d.double(forKey: "d") == 2.5 && d.bool(forKey: "b"))
        #expect(d.float(forKey: "f") == 1.5 && d.data(forKey: "data") == Data([1, 2, 3]))
        #expect(d.stringArray(forKey: "arr") == ["a", "b"] && (d.array(forKey: "arr") as? [String]) == ["a", "b"])
        #expect(d.dictionary(forKey: "dict")?["k"] as? Int == 1 && d.url(forKey: "url")?.path == "/tmp/x")
        #expect(d.object(forKey: "i") as? Int == 7)
        // Absent keys answer the way a real suite does.
        #expect(d.string(forKey: "none") == nil && d.integer(forKey: "none") == 0 && d.double(forKey: "none") == 0 && !d.bool(forKey: "none"))
        #expect(d.data(forKey: "none") == nil && d.object(forKey: "none") == nil && d.array(forKey: "none") == nil)
    }

    @Test func setNilAndRemoveObjectForgetTheValueButKeepTheRegisteredDefault() throws {
        let d = TemporaryDefaults.make()
        d.register(defaults: ["reg": 5, "flag": true])
        #expect(d.integer(forKey: "reg") == 5 && d.object(forKey: "reg") as? Int == 5 && d.bool(forKey: "flag"))
        d.set(9, forKey: "reg")
        #expect(d.integer(forKey: "reg") == 9)
        d.removeObject(forKey: "reg")
        #expect(d.integer(forKey: "reg") == 5, "a removed value falls back to the registered default")
        d.set("x", forKey: "k"); d.set(nil, forKey: "k")
        #expect(d.object(forKey: "k") == nil)
    }

    @Test func dictionaryRepresentationHoldsStoredAndRegisteredValuesAndStoredWins() throws {
        let d = TemporaryDefaults.make()
        d.register(defaults: ["a": 1, "b": 2])
        d.set(20, forKey: "b"); d.set(3, forKey: "c")
        let all = d.dictionaryRepresentation()
        #expect(all["a"] as? Int == 1 && all["b"] as? Int == 20 && all["c"] as? Int == 3)
    }

    @Test func numbersAndStringsConvertTheWayARealSuiteConvertsThem() throws {
        let d = TemporaryDefaults.make()
        d.set("12", forKey: "n"); d.set(NSNumber(value: 4), forKey: "num"); d.set(3, forKey: "asString")
        #expect(d.integer(forKey: "n") == 12 && d.integer(forKey: "num") == 4)
        #expect(d.string(forKey: "asString") == "3" && d.string(forKey: "num") == "4")
    }

    @Test func twoStoresAreIndependentAndNothingIsPersisted() throws {
        let a = TemporaryDefaults.make(), b = TemporaryDefaults.make()
        a.set("only-a", forKey: "k")
        #expect(b.string(forKey: "k") == nil)
        #expect(a.synchronize() && a.persistentDomain(forName: "flayer.system.tests.never") == nil)
        a.reset()
        #expect(a.isEmpty)
    }
}
