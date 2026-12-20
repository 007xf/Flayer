import Foundation
import Testing
@testable import Flayer

/// A test override is authoritative. A typo must fail the fixture rather than using an unrelated
/// Homebrew binary or silently skipping the test. With no override use the normal portable locator.
enum FixtureFFmpeg {
    static func executable(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        guard let path = environment["FLAYER_FFMPEG"] else {
            return BackendToolLocator.executable("ffmpeg", environment: environment)
        }
        var directory: ObjCBool = false
        guard path.hasPrefix("/"), FileManager.default.fileExists(atPath: path, isDirectory: &directory),
              !directory.boolValue, FileManager.default.isExecutableFile(atPath: path) else { return nil }
        return URL(fileURLWithPath: path)
    }

    static func makeProcess(environment: [String: String] = ProcessInfo.processInfo.environment) throws -> Process {
        let process = Process()
        process.executableURL = try #require(executable(environment: environment),
            "FLAYER_FFMPEG must name an absolute executable file when set")
        // Keep the fixture home/temp but not the Swift test runner's loader paths or user credentials.
        let allowed = Set(["HOME", "CFFIXED_USER_HOME", "TMPDIR", "PATH", "LANG", "LC_ALL", "LC_CTYPE"])
        process.environment = environment.filter { allowed.contains($0.key) }
        return process
    }

    static func shouldRun(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        environment["FLAYER_FFMPEG"] != nil || executable(environment: environment) != nil
    }
}

@Suite struct FixtureFFmpegTests {
    @Test func anExplicitFileWithSpacesOverridesAnEmptyPath() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let link = folder.appendingPathComponent("test ffmpeg")
        // Only path/executable detection is under test; no subprocess is launched here.
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/usr/bin/true")
        let env = ["PATH": "", "FLAYER_FFMPEG": link.path]
        #expect(FixtureFFmpeg.shouldRun(environment: env))
        #expect(FixtureFFmpeg.executable(environment: env)?.path == link.path)
    }

    @Test func aBrokenExplicitOverrideCannotSilentlySelectAnotherToolOrSkip() {
        for path in ["", "relative/path", "/usr/bin", "/flayer-fixture-missing-" + UUID().uuidString] {
            let env = ["FLAYER_FFMPEG": path]
            #expect(FixtureFFmpeg.shouldRun(environment: env))
            #expect(FixtureFFmpeg.executable(environment: env) == nil)
        }
    }

    @Test func generatorPreservesTheFixtureHomeButNotLoaderVariablesOrUnrelatedSettings() throws {
        let env = ["FLAYER_FFMPEG": "/usr/bin/true", "HOME": "/synthetic-home", "TMPDIR": "/synthetic-tmp",
                   "PATH": "/usr/bin:/bin", "DYLD_PRINT_LIBRARIES": "1", "DYLD_LIBRARY_PATH": "/fixture",
                   "__XPC_DYLD_PRIVATE": "test", "UNRELATED": "test"]
        let process = try FixtureFFmpeg.makeProcess(environment: env)
        #expect(process.executableURL?.path == "/usr/bin/true")
        #expect(process.environment == ["HOME": "/synthetic-home", "TMPDIR": "/synthetic-tmp", "PATH": "/usr/bin:/bin"])
    }

    @Test func withoutAnOverrideTheProductionLocatorDecides() {
        let env = ["PATH": "/usr/bin:/bin"]
        #expect(FixtureFFmpeg.executable(environment: env) == BackendToolLocator.executable("ffmpeg", environment: env))
    }
}
