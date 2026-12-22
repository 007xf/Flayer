import CryptoKit
import Darwin
import Foundation
import Testing
@testable import Flayer

/// Hermetic: every request is answered by a URLProtocol fixture under GitHub's host names,
/// release assets are tiny #!/bin/sh scripts that print their tag, and nothing reaches the
/// network. Each test uses its own components root and URL namespace.
@Suite("Helper component update channel", .serialized)
struct HelperComponentUpdaterTests {
    // MARK: Parsers

    @Test func checksumParserAcceptsOneEntryPerName() throws {
        let a = String(repeating: "a", count: 64), b = String(repeating: "B", count: 64)
        let text = "\(a)  yt-dlp_macos.zip\r\n\(b) *yt-dlp_macos\n\nnot a line\n\(a)  yt-dlp_macos.zip.extra\n"
        #expect(try HelperChecksum.digest(in: text, for: "yt-dlp_macos.zip") == a)
        #expect(try HelperChecksum.digest(in: text, for: "yt-dlp_macos") == b.lowercased())
        #expect(throws: HelperUpdateError.checksumUnavailable) { try HelperChecksum.digest(in: text, for: "yt-dlp") }
        let duplicate = text + "\(b)  yt-dlp_macos.zip\n"
        #expect(throws: HelperUpdateError.checksumUnavailable) { try HelperChecksum.digest(in: duplicate, for: "yt-dlp_macos.zip") }
        #expect(throws: HelperUpdateError.checksumUnavailable) { try HelperChecksum.digest(in: String(repeating: "g", count: 64) + "  x", for: "x") }
        // Sidecars may hold the bare digest; a sums file may not.
        #expect(try HelperChecksum.digest(in: a + "\n", for: "deno.zip", allowBare: true) == a)
        #expect(throws: HelperUpdateError.checksumUnavailable) { try HelperChecksum.digest(in: a + "\n", for: "deno.zip") }
    }

    @Test func versionsCompareNumerically() {
        let ordered = ["2025.11", "2026.10.26", "2026.11.2", "2026.11.2.1", "2026.11.10"]
        for (index, lower) in ordered.enumerated() {
            for higher in ordered[(index + 1)...] {
                #expect(HelperVersion.compare(lower, higher) == .orderedAscending, "\(lower) < \(higher)")
                #expect(HelperVersion.isNewer(higher, than: lower))
                #expect(!HelperVersion.isNewer(lower, than: higher))
            }
        }
        #expect(HelperVersion.compare("2026.08.06", "2026.8.6") == .orderedSame)
        #expect(HelperVersion.compare("v2.5.6", "2.5.6.0") == .orderedSame)
        #expect(HelperVersion.normalized("v2.5.6") == "2.5.6")
        for invalid in ["", "v", "2.5.6-rc1", "nightly", "1..2", "../2026", "2026.10.26 "] { #expect(HelperVersion.normalized(invalid) == nil, "\(invalid)") }
        #expect(HelperVersion.parse(output: Data("2026.10.26\n".utf8)) == "2026.10.26")
        #expect(HelperVersion.parse(output: Data("streamlink 8.6.2\n".utf8)) == "8.6.2")
        #expect(HelperVersion.parse(output: Data("deno 2.5.6 (stable, release, aarch64-apple-darwin)\nv8 14.0\ntypescript 5.9\n".utf8)) == "2.5.6")
        #expect(HelperVersion.parse(output: Data("usage: tool\n".utf8)) == nil)
    }

    @Test func releaseParserReadsTheRealYtDLPResponse() throws {
        let release = try HelperRelease.parse(Data(Self.realYtDLPRelease.utf8))
        #expect(release.tag == "2026.10.26" && release.version == "2026.10.26")
        let zip = try #require(release.asset(named: "yt-dlp_macos.zip"))
        #expect(zip.size == 54_165_284)
        #expect(zip.sha256 == "20d98fa608998eff87d1d35a6e9fb65e4b874639a6cc89addc19da3becde3ef1")
        #expect(zip.url.absoluteString == "https://github.com/yt-dlp/yt-dlp/releases/download/2026.10.26/yt-dlp_macos.zip")
        #expect(release.asset(named: "yt-dlp_macos")?.sha256 == "0f922c15ccc0b83eefa1c8bc9104e434318c4bf16e408e1ee93b7745a6efe0aa")
        #expect(release.asset(named: "SHA2-256SUMS")?.size == 1595)
        // The onedir zip is preferred over the onefile binary.
        let preferred = HelperComponentCatalog.ytDLP.assets.first { release.asset(named: $0.name) != nil }
        #expect(preferred?.name == "yt-dlp_macos.zip")
        #expect(throws: HelperUpdateError.invalidRelease) { try HelperRelease.parse(Data(#"{"tag_name":"nightly","assets":[]}"#.utf8)) }
        #expect(throws: HelperUpdateError.invalidRelease) { try HelperRelease.parse(Data(#"{"tag_name":"1.0","draft":true,"assets":[]}"#.utf8)) }
        let traversal = try HelperRelease.parse(Data(#"{"tag_name":"1.0","assets":[{"name":"../x","size":1,"browser_download_url":"https://github.com/x"}]}"#.utf8))
        #expect(traversal.assets.isEmpty)
    }

    // MARK: Install

    @Test func installsAVerifiedZipThatTheLocatorPrefers() async throws {
        let env = try Environment()
        defer { env.cleanup() }
        try await env.publishYtDLP("2026.11.2", redirectToAssetHost: true)
        let installed = try await env.updater().install(HelperComponentCatalog.ytDLP)
        #expect(installed.version == "2026.11.2" && installed.relativeExecutable == "yt-dlp_macos" && installed.asset == "yt-dlp_macos.zip")

        let state = try #require(HelperComponentStore.state(for: "yt-dlp", paths: env.paths))
        #expect(state.active == installed && state.previous == nil && state.latestSeen == "2026.11.2" && !state.preferBundled)
        let expected = env.paths.versions("yt-dlp").appendingPathComponent("2026.11.2/yt-dlp_macos").path
        #expect(HelperComponentStore.activeExecutable(for: "yt-dlp", paths: env.paths, environment: [:])?.path == expected)
        #expect(BackendToolLocator.executable("yt-dlp", environment: ["PATH": ""], components: env.paths)?.path == expected)
        #expect(LiveToolCapabilities.discover(environment: ["PATH": ""], components: env.paths).ytDLP?.path == expected)
        // An explicitly configured helper still wins over the update.
        #expect(BackendToolLocator.executable("yt-dlp", configuredPath: "/usr/bin/true", environment: ["PATH": ""], components: env.paths)?.path == "/usr/bin/true")
        let run = try await BackendProcess.run(executable: URL(fileURLWithPath: expected), arguments: ["--version"], timeout: 10)
        #expect(String(decoding: run.stdout, as: UTF8.self) == "2026.11.2\n")
        // The onedir tree arrives intact, with its relative link.
        let internalLink = env.paths.versions("yt-dlp").appendingPathComponent("2026.11.2/_internal/link.txt").path
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: internalLink) == "base_library.txt")

        #expect(Self.mode(env.paths.root) == 0o700 && Self.mode(env.paths.component("yt-dlp")) == 0o700)
        #expect(Self.mode(env.paths.versions("yt-dlp")) == 0o700 && Self.mode(env.paths.staging("yt-dlp")) == 0o700)
        #expect(Self.mode(env.paths.state("yt-dlp")) == 0o600)
        #expect(try FileManager.default.contentsOfDirectory(atPath: env.paths.staging("yt-dlp").path).isEmpty)

        let requests = ComponentReleaseFixture.requests(env.token)
        let api = try #require(requests.first { $0.url?.host == "api.github.com" })
        #expect(api.value(forHTTPHeaderField: "Accept") == "application/vnd.github+json")
        #expect(api.value(forHTTPHeaderField: "X-GitHub-Api-Version") == "2022-11-28")
        #expect(requests.allSatisfy { $0.value(forHTTPHeaderField: "User-Agent") == "Flayer/\(AppInfo.version)" })
        #expect(requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == nil && $0.value(forHTTPHeaderField: "Cookie") == nil })
        #expect(requests.contains { $0.url?.host == "release-assets.githubusercontent.com" }, "The allowlisted redirect was followed")
        await #expect(throws: HelperUpdateError.upToDate) { try await env.updater().install(HelperComponentCatalog.ytDLP) }
    }

    @Test func rawFallbackAssetInstallsWhenNoZipIsPublished() async throws {
        let env = try Environment()
        defer { env.cleanup() }
        try env.publish("yt-dlp/yt-dlp", tag: "2026.11.2", assets: [.init(name: "yt-dlp_macos", data: Self.script("2026.11.2"))], sums: "SHA2-256SUMS")
        let installed = try await env.updater().install(HelperComponentCatalog.ytDLP)
        #expect(installed.relativeExecutable == "yt-dlp_macos" && installed.asset == "yt-dlp_macos")
        let executable = try #require(HelperComponentStore.activeExecutable(for: "yt-dlp", paths: env.paths, environment: [:]))
        #expect(Self.mode(executable) == 0o755)
    }

    @Test func everyFailedInstallLeavesTheActiveVersionUntouched() async throws {
        enum Fault: CaseIterable {
            case hashMismatch, missingEntry, digestDisagrees, oversize, foreignRedirect, smokeExit, wrongVersion
            case dotDotEntry, absoluteSymlink, writeThroughSymlink, writeThroughCaseVariant, writeThroughDecomposedName, badSignature
        }
        for fault in Fault.allCases {
            let env = try Environment()
            defer { env.cleanup() }
            try await env.publishYtDLP("2026.11.2")
            try await env.updater().install(HelperComponentCatalog.ytDLP)
            let before = try Data(contentsOf: env.paths.state("yt-dlp"))
            let active = try #require(HelperComponentStore.activeExecutable(for: "yt-dlp", paths: env.paths, environment: [:]))

            let tag = "2026.11.3"
            var updater = env.updater()
            let expected: HelperUpdateError
            switch fault {
            case .hashMismatch:
                try await env.publishYtDLP(tag, apiDigest: .none, sumsDigest: String(repeating: "0", count: 64))
                expected = .checksumMismatch
            case .missingEntry:
                try await env.publishYtDLP(tag, omitSumsEntry: true)
                expected = .checksumUnavailable
            case .digestDisagrees:
                try await env.publishYtDLP(tag, apiDigest: .wrong)
                expected = .checksumMismatch
            case .oversize:
                try await env.publishYtDLP(tag, declaredSizeDelta: -10)
                expected = .transfer(.tooLarge)
            case .foreignRedirect:
                try await env.publishYtDLP(tag, redirect: "https://evil.example/asset.zip")
                expected = .transfer(.redirectRefused)
            case .smokeExit:
                try await env.publishYtDLP(tag, script: Self.script(tag, status: 1))
                expected = .smokeTestFailed
            case .wrongVersion:
                try await env.publishYtDLP(tag, script: Self.script("2026.11.4"))
                expected = .versionMismatch
            case .dotDotEntry:
                try await env.publishYtDLP(tag, archive: try await Self.craftedZip("dotdot", in: env.scratch))
                expected = .unsafeArchive
            case .absoluteSymlink:
                try await env.publishYtDLP(tag, archive: try await Self.craftedZip("symlink", in: env.scratch))
                expected = .unsafeArchive
            case .writeThroughSymlink:
                try await env.publishYtDLP(tag, archive: try await Self.craftedZip("through", in: env.scratch))
                expected = .unsafeArchive
            case .writeThroughCaseVariant:
                try await env.publishYtDLP(tag, archive: try await Self.craftedZip("case", in: env.scratch))
                expected = .unsafeArchive
            case .writeThroughDecomposedName:
                try await env.publishYtDLP(tag, archive: try await Self.craftedZip("nfd", in: env.scratch))
                expected = .unsafeArchive
            case .badSignature:
                try await env.publishYtDLP(tag)
                updater = env.updater(validator: RejectingValidator())
                expected = .signatureInvalid
            }
            await #expect(throws: expected, "\(fault)") { try await updater.install(HelperComponentCatalog.ytDLP) }
            #expect(try Data(contentsOf: env.paths.state("yt-dlp")) == before, "\(fault): state.json is byte-identical")
            #expect(try FileManager.default.contentsOfDirectory(atPath: env.paths.staging("yt-dlp").path).isEmpty, "\(fault): staging is empty")
            #expect(try FileManager.default.contentsOfDirectory(atPath: env.paths.versions("yt-dlp").path) == ["2026.11.2"], "\(fault)")
            #expect(HelperComponentStore.activeExecutable(for: "yt-dlp", paths: env.paths, environment: [:]) == active, "\(fault)")
            #expect(!FileManager.default.fileExists(atPath: env.paths.staging("yt-dlp").deletingLastPathComponent().appendingPathComponent("escaped.txt").path))
            #expect(!FileManager.default.fileExists(atPath: env.scratch.appendingPathComponent("outside/escaped.txt").path), "\(fault)")
            if fault == .foreignRedirect {
                #expect(!ComponentReleaseFixture.allRequests().contains { $0.url?.host == "evil.example" }, "The foreign host receives nothing")
            }
        }
    }

    @Test func rollbackPruningAndBundledPreference() async throws {
        let env = try Environment()
        defer { env.cleanup() }
        let updater = env.updater()
        for tag in ["2026.11.2", "2026.11.3", "2026.11.4"] {
            try await env.publishYtDLP(tag)
            try await updater.install(HelperComponentCatalog.ytDLP)
        }
        var state = try #require(HelperComponentStore.state(for: "yt-dlp", paths: env.paths))
        #expect(state.active?.version == "2026.11.4" && state.previous?.version == "2026.11.3")
        #expect(try FileManager.default.contentsOfDirectory(atPath: env.paths.versions("yt-dlp").path).sorted() == ["2026.11.3", "2026.11.4"])

        try await updater.rollback("yt-dlp")
        state = try #require(HelperComponentStore.state(for: "yt-dlp", paths: env.paths))
        #expect(state.active?.version == "2026.11.3" && state.previous?.version == "2026.11.4")
        #expect(BackendToolLocator.executable("yt-dlp", environment: ["PATH": ""], components: env.paths)?.path
                == env.paths.versions("yt-dlp").appendingPathComponent("2026.11.3/yt-dlp_macos").path)

        try await updater.useBundled("yt-dlp")
        #expect(HelperComponentStore.activeExecutable(for: "yt-dlp", paths: env.paths, environment: [:]) == nil)
        #expect(BackendToolLocator.executable("yt-dlp", environment: ["PATH": ""], components: env.paths)?.path.hasPrefix(env.paths.root.path) != true)

        // Updating to a version still on disk switches back without downloading it again.
        let downloads = ComponentReleaseFixture.requests(env.token).filter { $0.url?.lastPathComponent == "yt-dlp_macos.zip" }.count
        let switched = try await updater.install(HelperComponentCatalog.ytDLP)
        #expect(switched.version == "2026.11.4")
        #expect(ComponentReleaseFixture.requests(env.token).filter { $0.url?.lastPathComponent == "yt-dlp_macos.zip" }.count == downloads)
        state = try #require(HelperComponentStore.state(for: "yt-dlp", paths: env.paths))
        #expect(state.active?.version == "2026.11.4" && state.previous?.version == "2026.11.3" && !state.preferBundled)

        try FileManager.default.removeItem(at: env.paths.versions("yt-dlp").appendingPathComponent("2026.11.3"))
        await #expect(throws: HelperUpdateError.nothingToRollBack) { try await updater.rollback("yt-dlp") }
    }

    @Test func tamperedCorruptOrBundleOnlyStateIsIgnored() async throws {
        let env = try Environment()
        defer { env.cleanup() }
        try await env.publishYtDLP("2026.11.2")
        try await env.updater().install(HelperComponentCatalog.ytDLP)
        let executable = try #require(HelperComponentStore.activeExecutable(for: "yt-dlp", paths: env.paths, environment: [:]))
        let good = try Data(contentsOf: env.paths.state("yt-dlp"))

        #expect(HelperComponentStore.activeExecutable(for: "yt-dlp", paths: env.paths, environment: ["FLAYER_BUNDLED_DEPENDENCIES_ONLY": "1"]) == nil)
        let isolated = BackendToolLocator.executable("yt-dlp", environment: ["PATH": "", "FLAYER_BUNDLED_DEPENDENCIES_ONLY": "1"], components: env.paths)
        #expect(isolated?.path != executable.path)

        chmod(executable.path, 0o775)
        #expect(HelperComponentStore.activeExecutable(for: "yt-dlp", paths: env.paths, environment: [:]) == nil, "Group-writable")
        chmod(executable.path, 0o755)
        #expect(HelperComponentStore.activeExecutable(for: "yt-dlp", paths: env.paths, environment: [:]) == executable)

        try Data("{not json".utf8).write(to: env.paths.state("yt-dlp"))
        #expect(HelperComponentStore.activeExecutable(for: "yt-dlp", paths: env.paths, environment: [:]) == nil, "Corrupt state")
        var escaping = try HelperComponentStore.decoder.decode(HelperComponentState.self, from: good)
        escaping.active?.relativeExecutable = "../../../../../../bin/sh"
        try HelperComponentUpdater.write(escaping, name: "yt-dlp", paths: env.paths)
        #expect(HelperComponentStore.activeExecutable(for: "yt-dlp", paths: env.paths, environment: [:]) == nil, "Escaping path")
        try good.write(to: env.paths.state("yt-dlp"))
        #expect(HelperComponentStore.activeExecutable(for: "yt-dlp", paths: env.paths, environment: [:]) == executable)

        let handle = try FileHandle(forWritingTo: executable)
        try handle.seekToEnd(); try handle.write(contentsOf: Data("# tampered\n".utf8)); try handle.close()
        #expect(HelperComponentStore.activeExecutable(for: "yt-dlp", paths: env.paths, environment: [:]) == nil, "Tampered binary")
        #expect(BackendToolLocator.executable("yt-dlp", environment: ["PATH": ""], components: env.paths)?.path != executable.path)
    }

    @Test func denoSidecarInstallHandsTheRuntimeToYtDLP() async throws {
        let env = try Environment()
        defer { env.cleanup() }
        try await env.publishYtDLP("2026.11.2")
        try await env.updater().install(HelperComponentCatalog.ytDLP)
        let asset = HelperComponentCatalog.deno.assets[0].name
        let zip = try await Self.zip(["deno": (Self.script("deno 2.5.6 (stable, release, aarch64-apple-darwin)"), 0o755)], in: env.scratch)
        try env.publish("denoland/deno", tag: "v2.5.6", assets: [.init(name: asset, data: zip)], sidecar: ".sha256sum")
        let deno = try await env.updater().install(HelperComponentCatalog.deno)
        #expect(deno.version == "2.5.6" && deno.relativeExecutable == "deno")
        let denoPath = env.paths.versions("deno").appendingPathComponent("2.5.6/deno").path

        let capabilities = LiveToolCapabilities.discover(environment: ["PATH": ""], components: env.paths)
        #expect(capabilities.ytDLPJSRuntime?.path == denoPath)
        let request = URL(fileURLWithPath: "/tmp/flayer-request.urls")
        let arguments = LiveResolver.arguments(for: .ytDLP, requestFile: request, jsRuntime: capabilities.ytDLPJSRuntime)
        #expect(Array(arguments.suffix(2)) == ["--js-runtimes", "deno:" + denoPath])
        #expect(!LiveResolver.arguments(for: .streamlink, requestFile: request, jsRuntime: capabilities.ytDLPJSRuntime).contains("--js-runtimes"))
        #expect(!LiveResolver.arguments(for: .ytDLP, requestFile: request).contains("--js-runtimes"))
        let input = try LivePrivateToolInput(provider: .ytDLP, url: URL(string: "https://www.youtube.com/watch?v=x")!, jsRuntime: capabilities.ytDLPJSRuntime)
        defer { input.cleanup() }
        #expect(input.arguments.contains("deno:" + denoPath))

        // A yt-dlp that predates --js-runtimes never receives it.
        let old = try Environment()
        defer { old.cleanup() }
        try await old.publishYtDLP("2025.10.22")
        try await old.updater().install(HelperComponentCatalog.ytDLP)
        try old.publish("denoland/deno", tag: "v2.5.6", assets: [.init(name: asset, data: zip)], sidecar: ".sha256sum")
        try await old.updater().install(HelperComponentCatalog.deno)
        #expect(LiveToolCapabilities.discover(environment: ["PATH": ""], components: old.paths).ytDLPJSRuntime == nil)
    }

    @Test func streamlinkIsCheckOnlyAndChecksAreRecorded() async throws {
        let env = try Environment()
        defer { env.cleanup() }
        let updater = env.updater()
        let streamlink = HelperComponentCatalog.streamlink(channel: nil)
        #expect(!streamlink.installable && streamlink.repository == "streamlink/streamlink")
        #expect(HelperComponentCatalog.streamlink(channel: "flayer-project/streamlink-macos").installable)
        #expect(!HelperComponentCatalog.streamlink(channel: "../streamlink").installable)
        try env.publish("streamlink/streamlink", tag: "8.7.0", assets: [])
        await #expect(throws: HelperUpdateError.checkOnly) { try await updater.install(streamlink) }

        #expect(HelperComponentUpdater.isWeeklyCheckDue(paths: env.paths))
        let release = try await updater.check(streamlink)
        #expect(release.version == "8.7.0")
        let recorded = try #require(HelperComponentStore.state(for: "streamlink", paths: env.paths))
        #expect(recorded.latestSeen == "8.7.0" && recorded.active == nil)
        #expect(abs(recorded.lastCheck?.timeIntervalSinceNow ?? -100) < 60)

        // yt-dlp and deno have no fixture release here: the failures still count as checked.
        let releases = await updater.checkAll()
        #expect(releases.keys.sorted() == ["streamlink"])
        #expect(!HelperComponentUpdater.isWeeklyCheckDue(paths: env.paths))
        #expect(HelperComponentUpdater.isWeeklyCheckDue(paths: env.paths, now: Date().addingTimeInterval(8 * 24 * 3600)))

        ComponentReleaseFixture.set(env.endpoints.latestRelease("yt-dlp/yt-dlp").absoluteString,
                                    .init(status: 403, headers: ["X-RateLimit-Remaining": "0"]))
        await #expect(throws: HelperUpdateError.rateLimited) { try await updater.check(HelperComponentCatalog.ytDLP) }
    }

    @Test func aNewerBundledHelperIsNeverShadowed() async throws {
        let env = try Environment()
        defer { env.cleanup() }
        let bundled = env.scratch.appendingPathComponent("bundled-yt-dlp")
        try Self.script("2026.12.1").write(to: bundled)
        chmod(bundled.path, 0o755)
        let updater = env.updater(bundled: bundled)

        try await env.publishYtDLP("2026.11.2")
        await #expect(throws: HelperUpdateError.upToDate) { try await updater.install(HelperComponentCatalog.ytDLP) }
        #expect(HelperComponentStore.state(for: "yt-dlp", paths: env.paths)?.active == nil)

        try await env.publishYtDLP("2026.12.5")
        try await updater.install(HelperComponentCatalog.ytDLP)
        var status = await updater.status(HelperComponentCatalog.ytDLP)
        #expect(status.bundledVersion == "2026.12.1" && status.activeExecutable != nil && !status.state.preferBundled)

        // A later Flayer ships the same or a newer helper: the bundled copy takes over.
        try Self.script("2026.12.5").write(to: bundled)
        chmod(bundled.path, 0o755)
        status = await updater.status(HelperComponentCatalog.ytDLP)
        #expect(status.state.preferBundled && status.activeExecutable == nil)
        #expect(HelperComponentStore.state(for: "yt-dlp", paths: env.paths)?.preferBundled == true)
        #expect(!HelperComponentUpdater.offersUpdate("2026.12.5", state: status.state, bundledVersion: status.bundledVersion))
        #expect(HelperComponentUpdater.offersUpdate("2026.12.6", state: status.state, bundledVersion: status.bundledVersion))
    }

    @Test func aChangedBundledHelperIsComparedAgainWithoutTheSettingsSection() async throws {
        let env = try Environment()
        defer { env.cleanup() }
        let bundled = env.scratch.appendingPathComponent("bundled-yt-dlp")
        // A Flayer update replaces the app bundle, so the bundled helper is a new file.
        func ship(_ version: String) throws {
            try? FileManager.default.removeItem(at: bundled)
            try Self.script(version).write(to: bundled)
            chmod(bundled.path, 0o755)
        }
        try ship("2026.12.1")
        let updater = env.updater(bundled: bundled)
        try await env.publishYtDLP("2026.12.5")
        try await updater.install(HelperComponentCatalog.ytDLP)
        let downloaded = env.paths.versions("yt-dlp").appendingPathComponent("2026.12.5/yt-dlp_macos").path
        func inUse() -> String? { HelperComponentStore.activeExecutable(for: "yt-dlp", paths: env.paths, environment: [:], bundled: bundled)?.path }
        #expect(inUse() == downloaded)
        #expect(HelperComponentStore.state(for: "yt-dlp", paths: env.paths)?.comparedBundled == HelperComponentStore.bundledIdentity(of: bundled))

        // The new bundled helper is used at once, before any status() call, until the versions are compared.
        try ship("2026.12.2")
        #expect(inUse() == nil)
        await updater.reconcileBundled()
        #expect(inUse() == downloaded, "Still older than the update")
        #expect(HelperComponentStore.state(for: "yt-dlp", paths: env.paths)?.preferBundled == false)

        try ship("2026.12.5")
        #expect(inUse() == nil)
        await updater.reconcileBundled()
        let state = try #require(HelperComponentStore.state(for: "yt-dlp", paths: env.paths))
        #expect(state.preferBundled && inUse() == nil, "The same version now ships with Flayer")

        // state.json from before comparisons were recorded: the update waits for one while a bundled helper exists.
        var legacy = state
        legacy.preferBundled = false; legacy.comparedBundled = nil
        try HelperComponentUpdater.write(legacy, name: "yt-dlp", paths: env.paths)
        #expect(!String(decoding: try Data(contentsOf: env.paths.state("yt-dlp")), as: UTF8.self).contains("comparedBundled"))
        #expect(inUse() == nil)
        #expect(HelperComponentStore.activeExecutable(for: "yt-dlp", paths: env.paths, environment: [:], bundled: nil)?.path == downloaded,
                "Without a bundled helper the verified update is used")
    }

    /// Regression: one failed probe of a new bundled helper (a timeout on the first launch after a Flayer
    /// update) recorded it as compared, so an older download shadowed it until the settings section opened.
    @Test func aFailedBundledProbeIsTriedAgainBeforeTheUpdateIsKept() async throws {
        let env = try Environment()
        defer { env.cleanup() }
        let bundled = env.scratch.appendingPathComponent("bundled-yt-dlp"), busy = env.scratch.appendingPathComponent("probe-fails")
        func ship(_ data: Data) throws {
            try? FileManager.default.removeItem(at: bundled)
            try data.write(to: bundled)
            chmod(bundled.path, 0o755)
        }
        try ship(Self.script("2026.12.1"))
        let updater = env.updater(bundled: bundled)
        try await env.publishYtDLP("2026.12.5")
        try await updater.install(HelperComponentCatalog.ytDLP)
        func inUse() -> String? { HelperComponentStore.activeExecutable(for: "yt-dlp", paths: env.paths, environment: [:], bundled: bundled)?.path }
        func state() throws -> HelperComponentState { try #require(HelperComponentStore.state(for: "yt-dlp", paths: env.paths)) }

        // The newer bundled helper fails its first probe only; the file itself does not change.
        try Data().write(to: busy)
        try ship(Data("#!/bin/sh\n[ -f '\(busy.path)' ] && exit 1\necho '2026.12.6'\n".utf8))
        await updater.reconcileBundled()
        #expect(inUse() == nil, "The bundled helper stays in use until it is compared")
        #expect(try state().comparedBundled != HelperComponentStore.bundledIdentity(of: bundled))
        #expect(try state().bundledProbeFailures == 1)

        try FileManager.default.removeItem(at: busy)
        await updater.reconcileBundled()
        let compared = try state()
        #expect(compared.preferBundled && compared.bundledProbeFailures == nil && inUse() == nil, "The newer bundled helper is kept")
        #expect(compared.comparedBundled == HelperComponentStore.bundledIdentity(of: bundled))
    }

    @Test func aBundledHelperThatNeverReportsAVersionLeavesTheUpdateInUse() async throws {
        let env = try Environment()
        defer { env.cleanup() }
        let bundled = env.scratch.appendingPathComponent("bundled-yt-dlp")
        try Self.script("2026.12.1").write(to: bundled)
        chmod(bundled.path, 0o755)
        let updater = env.updater(bundled: bundled)
        try await env.publishYtDLP("2026.12.5")
        try await updater.install(HelperComponentCatalog.ytDLP)
        let downloaded = env.paths.versions("yt-dlp").appendingPathComponent("2026.12.5/yt-dlp_macos").path
        func inUse() -> String? { HelperComponentStore.activeExecutable(for: "yt-dlp", paths: env.paths, environment: [:], bundled: bundled)?.path }

        try FileManager.default.removeItem(at: bundled)
        try Self.script("no version", status: 1).write(to: bundled)
        chmod(bundled.path, 0o755)
        // Each launch has its own updater; one failure counts per launch.
        for attempt in 1..<HelperComponentUpdater.bundledProbeAttempts {
            await env.updater(bundled: bundled).reconcileBundled()
            #expect(inUse() == nil && HelperComponentStore.state(for: "yt-dlp", paths: env.paths)?.bundledProbeFailures == attempt)
        }
        await env.updater(bundled: bundled).reconcileBundled()
        let state = try #require(HelperComponentStore.state(for: "yt-dlp", paths: env.paths))
        #expect(inUse() == downloaded && !state.preferBundled && state.bundledProbeFailures == nil)
        #expect(state.comparedBundled == HelperComponentStore.bundledIdentity(of: bundled))
    }

    /// Regression: every status() call counted a failed probe, so the settings section (or overlapping calls)
    /// used up the attempts in one session, and failures of one bundled file carried over to the next one.
    @Test func failedBundledProbesCountOncePerLaunchAndBundledFile() async throws {
        let env = try Environment()
        defer { env.cleanup() }
        let bundled = env.scratch.appendingPathComponent("bundled-yt-dlp")
        func ship(_ output: String) throws {
            try? FileManager.default.removeItem(at: bundled)
            try Self.script(output, status: 1).write(to: bundled)
            chmod(bundled.path, 0o755)
        }
        try Self.script("2026.12.1").write(to: bundled)
        chmod(bundled.path, 0o755)
        try await env.publishYtDLP("2026.12.5")
        try await env.updater(bundled: bundled).install(HelperComponentCatalog.ytDLP)
        func inUse() -> String? { HelperComponentStore.activeExecutable(for: "yt-dlp", paths: env.paths, environment: [:], bundled: bundled)?.path }
        func state() throws -> HelperComponentState { try #require(HelperComponentStore.state(for: "yt-dlp", paths: env.paths)) }
        #expect(HelperComponentUpdater.bundledProbeAttempts > 2)

        try ship("no version")
        let first = HelperComponentStore.bundledIdentity(of: bundled)
        let launch = env.updater(bundled: bundled)
        async let a = launch.status(HelperComponentCatalog.ytDLP)
        async let b = launch.status(HelperComponentCatalog.ytDLP)
        _ = await (a, b)
        await launch.reconcileBundled()
        _ = await launch.status(HelperComponentCatalog.ytDLP)
        #expect(try state().bundledProbeFailures == 1 && state().probedBundled == first, "overlapping and repeated calls count once")
        #expect(inUse() == nil)

        await env.updater(bundled: bundled).reconcileBundled()
        #expect(try state().bundledProbeFailures == 2, "the next launch tries again")

        // A Flayer update ships another file whose probe fails too: its count starts over.
        try ship("still no version")
        let second = HelperComponentStore.bundledIdentity(of: bundled)
        #expect(second != first)
        await env.updater(bundled: bundled).reconcileBundled()
        #expect(try state().bundledProbeFailures == 1 && state().probedBundled == second)
        #expect(try state().comparedBundled != second && inUse() == nil, "not kept on failures of the previous file")
    }

    /// The same app reached through another path (App Translocation, a remounted disk image) is not a
    /// different bundled helper; a replaced file is.
    @Test func theBundledIdentityIsTheFileNotItsPath() throws {
        let env = try Environment()
        defer { env.cleanup() }
        let bundled = env.scratch.appendingPathComponent("bundled-yt-dlp")
        try Self.script("2026.12.1").write(to: bundled)
        let elsewhere = env.scratch.appendingPathComponent("Translocated/yt-dlp")
        try FileManager.default.createDirectory(at: elsewhere.deletingLastPathComponent(), withIntermediateDirectories: true)
        #expect(link(bundled.path, elsewhere.path) == 0)
        let identity = try #require(HelperComponentStore.bundledIdentity(of: bundled))
        #expect(HelperComponentStore.bundledIdentity(of: elsewhere) == identity)
        let copy = env.scratch.appendingPathComponent("copied-yt-dlp")
        try FileManager.default.copyItem(at: bundled, to: copy)
        #expect(HelperComponentStore.bundledIdentity(of: copy) != identity)

        // A comparison recorded with the former path and device fields still matches.
        let recorded = Data(("{\"path\":\"/Applications/Flayer.app/Contents/MacOS/yt-dlp\",\"device\":16777230,\"inode\":\(identity.inode),"
            + "\"size\":\(identity.size),\"modified\":\(identity.modified),\"modifiedNanoseconds\":\(identity.modifiedNanoseconds)}").utf8)
        #expect(try JSONDecoder().decode(HelperComponentState.BundledIdentity.self, from: recorded) == identity)
    }

    /// The prescan itself, independent of how this macOS's ditto treats archived links.
    @Test func prescanRefusesEntriesBelowAnySpellingOfAnArchivedSymlink() async throws {
        let env = try Environment()
        defer { env.cleanup() }
        func prescan(_ data: Data) throws {
            let url = env.scratch.appendingPathComponent("prescan-" + UUID().uuidString + ".zip")
            try data.write(to: url)
            try HelperArchive.prescan(url)
        }
        for kind in ["through", "case", "nfd"] {
            let zip = try await Self.craftedZip(kind, in: env.scratch)
            #expect(throws: HelperUpdateError.unsafeArchive, "\(kind)") { try prescan(zip) }
        }
        // A sibling whose name only starts with the link's name is not below it.
        let benign = try await Self.zip(["yt-dlp_macos": (Self.script("1.0"), 0o755), "_Internal2/data.txt": (Data("x".utf8), 0o644)],
                                        symlinks: ["_internal": "_Internal2"], in: env.scratch)
        try prescan(benign)
    }

    // MARK: Code signature

    @Test func codeSignatureValidatorChecksEverySlice() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-codesign-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let intact = directory.appendingPathComponent("echo")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/echo"), to: intact)
        _ = try HelperCodeSignatureValidator().validate(intact)

        var bytes = try Data(contentsOf: intact)
        let magic = bytes.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        // Fat header: the first slice's offset is the third big-endian word of fat_arch[0].
        let slice = magic == 0xCAFE_BABE ? Int(bytes[16..<20].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }) : 0
        bytes[slice + 0x1000] ^= 0xFF
        let flipped = directory.appendingPathComponent("echo-flipped")
        try bytes.write(to: flipped)
        chmod(flipped.path, 0o755)
        #expect(throws: HelperUpdateError.signatureInvalid) { try HelperCodeSignatureValidator().validate(flipped) }

        let script = directory.appendingPathComponent("script")
        try Self.script("1.0").write(to: script)
        chmod(script.path, 0o755)
        #expect(throws: HelperUpdateError.signatureInvalid) { try HelperCodeSignatureValidator().validate(script) }
    }

    // MARK: Fixtures

    static func script(_ output: String, status: Int32 = 0) -> Data {
        Data("#!/bin/sh\necho '\(output)'\nexit \(status)\n".utf8)
    }

    static func sha256(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    static func mode(_ url: URL) -> Int {
        ((try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions]) as? NSNumber)?.intValue ?? -1
    }

    /// Builds a zip with ditto from regular files and relative symlinks.
    static func zip(_ files: [String: (Data, Int)], symlinks: [String: String] = [:], in scratch: URL) async throws -> Data {
        let folder = scratch.appendingPathComponent("zip-" + UUID().uuidString, isDirectory: true)
        for (path, (data, mode)) in files {
            let url = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
            chmod(url.path, mode_t(mode))
        }
        for (path, target) in symlinks {
            try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent(path).path, withDestinationPath: target)
        }
        let archive = scratch.appendingPathComponent("archive-" + UUID().uuidString + ".zip")
        let result = try await BackendProcess.run(executable: URL(fileURLWithPath: "/usr/bin/ditto"), arguments: ["-c", "-k", folder.path, archive.path], timeout: 30)
        #expect(result.status == 0)
        return try Data(contentsOf: archive)
    }

    /// Zips that ditto alone would not refuse: a "../" entry, an absolute symlink, or an
    /// entry written through an archived symlink to `<scratch>/outside`, also under a
    /// differently cased or canonically decomposed spelling of the link's name.
    static func craftedZip(_ kind: String, in scratch: URL) async throws -> Data {
        let scripts = scratch.appendingPathComponent("scripts-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        let generator = scripts.appendingPathComponent("make_zip.py")
        try Data("""
        import sys, zipfile
        out, kind, outside = sys.argv[1], sys.argv[2], sys.argv[3]
        with zipfile.ZipFile(out, 'w') as z:
            entry = zipfile.ZipInfo('yt-dlp_macos'); entry.create_system = 3; entry.external_attr = 0o100755 << 16
            z.writestr(entry, "#!/bin/sh\\necho '2026.11.3'\\n")
            if kind == 'dotdot':
                bad = zipfile.ZipInfo('../escaped.txt'); bad.create_system = 3; bad.external_attr = 0o100644 << 16
                z.writestr(bad, 'x')
            else:
                link = zipfile.ZipInfo('caf\\u00e9' if kind == 'nfd' else '_internal'); link.create_system = 3; link.external_attr = 0o120777 << 16
                z.writestr(link, '/etc' if kind == 'symlink' else outside)
                below = {'through': '_internal', 'case': '_INTERNAL', 'nfd': 'cafe\\u0301'}.get(kind)
                if below:
                    inner = zipfile.ZipInfo(below + '/escaped.txt'); inner.create_system = 3; inner.external_attr = 0o100644 << 16
                    z.writestr(inner, 'x')
        """.utf8).write(to: generator)
        let outside = scratch.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let archive = scratch.appendingPathComponent("crafted-" + UUID().uuidString + ".zip")
        let result = try await BackendProcess.run(executable: URL(fileURLWithPath: "/usr/bin/python3"),
                                                  arguments: ["-I", generator.path, archive.path, kind, outside.path], timeout: 60)
        #expect(result.status == 0)
        return try Data(contentsOf: archive)
    }

    struct FixtureAsset {
        enum Digest { case correct, none, wrong }
        var name: String
        var data: Data
        var digest: Digest = .correct
        var declaredSize: Int?
        var redirect: String?
    }

    /// One components root plus one URL namespace under the GitHub host names.
    struct Environment {
        let token = "t" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
        let scratch: URL
        let paths: HelperComponentPaths

        init() throws {
            scratch = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-components-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            paths = HelperComponentPaths(root: scratch.appendingPathComponent("Components", isDirectory: true))
        }

        func cleanup() { HelperArchive.remove(scratch) }

        var endpoints: HelperUpdateEndpoints {
            HelperUpdateEndpoints(apiBase: URL(string: "https://api.github.com/\(token)/")!, downloadHosts: HelperUpdateEndpoints.github.downloadHosts) {
                let configuration = URLSessionConfiguration.ephemeral
                configuration.protocolClasses = [ComponentReleaseFixture.self]
                return configuration
            }
        }

        func updater(validator: any HelperSignatureValidating = PermissiveValidator(), bundled: URL? = nil) -> HelperComponentUpdater {
            HelperComponentUpdater(paths: paths, endpoints: endpoints, signatureValidator: validator) { name in name == "yt-dlp" ? bundled : nil }
        }

        func publish(_ repository: String, tag: String, assets: [FixtureAsset], sums: String? = nil, sidecar: String? = nil,
                     sumsDigest: String? = nil, omitSumsEntry: Bool = false) throws {
            var all = assets
            if let sums {
                let lines = assets.filter { !(omitSumsEntry && $0.name.hasSuffix(".zip")) }
                    .map { (sumsDigest ?? HelperComponentUpdaterTests.sha256($0.data)) + "  " + $0.name }
                all.append(.init(name: sums, data: Data((lines.joined(separator: "\n") + "\n").utf8)))
            }
            if let sidecar {
                for asset in assets { all.append(.init(name: asset.name + sidecar, data: Data((HelperComponentUpdaterTests.sha256(asset.data) + "  " + asset.name + "\n").utf8))) }
            }
            var list: [[String: Any]] = []
            for asset in all {
                let url = "https://github.com/\(token)/\(repository)/releases/download/\(tag)/\(asset.name)"
                var entry: [String: Any] = ["name": asset.name, "size": asset.declaredSize ?? asset.data.count, "state": "uploaded",
                                            "content_type": "application/octet-stream", "browser_download_url": url]
                switch asset.digest {
                case .correct: entry["digest"] = "sha256:" + HelperComponentUpdaterTests.sha256(asset.data)
                case .wrong: entry["digest"] = "sha256:" + String(repeating: "e", count: 64)
                case .none: break
                }
                list.append(entry)
                if let redirect = asset.redirect {
                    ComponentReleaseFixture.set(url, .init(redirect: redirect))
                } else {
                    ComponentReleaseFixture.set(url, .init(body: asset.data))
                }
            }
            let body = try JSONSerialization.data(withJSONObject: ["tag_name": tag, "name": tag, "draft": false, "prerelease": false, "assets": list])
            ComponentReleaseFixture.set(endpoints.latestRelease(repository).absoluteString, .init(body: body))
        }

        /// A yt-dlp onedir zip whose executable prints `tag`.
        func publishYtDLP(_ tag: String, script: Data? = nil, archive: Data? = nil, apiDigest: FixtureAsset.Digest = .correct,
                          sumsDigest: String? = nil, omitSumsEntry: Bool = false, declaredSizeDelta: Int = 0,
                          redirect: String? = nil, redirectToAssetHost: Bool = false) async throws {
            let data: Data
            if let archive { data = archive } else {
                data = try await HelperComponentUpdaterTests.zip(
                    ["yt-dlp_macos": (script ?? HelperComponentUpdaterTests.script(tag), 0o755), "_internal/base_library.txt": (Data("library".utf8), 0o644)],
                    symlinks: ["_internal/link.txt": "base_library.txt"], in: scratch)
            }
            var asset = FixtureAsset(name: "yt-dlp_macos.zip", data: data, digest: apiDigest)
            if declaredSizeDelta != 0 { asset.declaredSize = data.count + declaredSizeDelta }
            if let redirect { asset.redirect = redirect }
            if redirectToAssetHost {
                let target = "https://release-assets.githubusercontent.com/\(token)/\(tag)/yt-dlp_macos.zip"
                ComponentReleaseFixture.set(target, .init(body: data))
                asset.redirect = target
            }
            try publish("yt-dlp/yt-dlp", tag: tag, assets: [asset], sums: "SHA2-256SUMS", sumsDigest: sumsDigest, omitSumsEntry: omitSumsEntry)
        }
    }

    struct PermissiveValidator: HelperSignatureValidating {
        func validate(_ executable: URL) throws -> HelperSignatureInfo { .init(teamID: nil) }
    }
    struct RejectingValidator: HelperSignatureValidating {
        func validate(_ executable: URL) throws -> HelperSignatureInfo { throw HelperUpdateError.signatureInvalid }
    }

    /// Trimmed from the GitHub API response for yt-dlp 2026.10.26 (uploader and
    /// download-count fields removed; names, sizes, digests and URLs unchanged).
    static let realYtDLPRelease = #"""
    {"url":"https://api.github.com/repos/yt-dlp/yt-dlp/releases/424834875","html_url":"https://github.com/yt-dlp/yt-dlp/releases/tag/2026.10.26",
     "id":424834875,"tag_name":"2026.10.26","target_commitish":"master","name":"yt-dlp 2026.10.26","draft":false,"immutable":true,"prerelease":false,
     "created_at":"2026-10-26T22:07:14Z","published_at":"2026-10-26T22:25:26Z","assets":[
      {"name":"SHA2-256SUMS","label":"","content_type":"application/octet-stream","state":"uploaded","size":1595,
       "digest":"sha256:0d7ec4303a02bcbe66154d478852cdf2e07688d39dc4597316e4424ac4e74356",
       "browser_download_url":"https://github.com/yt-dlp/yt-dlp/releases/download/2026.10.26/SHA2-256SUMS"},
      {"name":"SHA2-256SUMS.sig","label":"","content_type":"application/pgp-signature","state":"uploaded","size":566,
       "digest":"sha256:f05740ee44224bc5ccd5571ae2b526e91a5c22fdbb5335f1351ba9d928d877cb",
       "browser_download_url":"https://github.com/yt-dlp/yt-dlp/releases/download/2026.10.26/SHA2-256SUMS.sig"},
      {"name":"yt-dlp_macos","label":"","content_type":"application/octet-stream","state":"uploaded","size":37466304,
       "digest":"sha256:0f922c15ccc0b83eefa1c8bc9104e434318c4bf16e408e1ee93b7745a6efe0aa",
       "browser_download_url":"https://github.com/yt-dlp/yt-dlp/releases/download/2026.10.26/yt-dlp_macos"},
      {"name":"yt-dlp_macos.zip","label":"","content_type":"application/zip","state":"uploaded","size":54165284,
       "digest":"sha256:20d98fa608998eff87d1d35a6e9fb65e4b874639a6cc89addc19da3becde3ef1",
       "browser_download_url":"https://github.com/yt-dlp/yt-dlp/releases/download/2026.10.26/yt-dlp_macos.zip"}],
     "tarball_url":"https://api.github.com/repos/yt-dlp/yt-dlp/tarball/2026.10.26"}
    """#
}

/// Answers every request from an in-memory table keyed by absolute URL and records
/// the requests. Unknown URLs get 404, so nothing can fall through to the network.
final class ComponentReleaseFixture: URLProtocol, @unchecked Sendable {
    struct Route {
        var status = 200
        var headers: [String: String] = [:]
        var body = Data()
        var redirect: String?
    }
    private static let lock = NSLock()
    private static var routes: [String: Route] = [:]
    private static var log: [URLRequest] = []

    static func set(_ url: String, _ route: Route) { lock.lock(); routes[url] = route; lock.unlock() }
    static func allRequests() -> [URLRequest] { lock.lock(); defer { lock.unlock() }; return log }
    static func requests(_ token: String) -> [URLRequest] { allRequests().filter { $0.url?.path.contains("/" + token + "/") == true } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return }
        Self.lock.lock(); Self.log.append(request); let stored = Self.routes[url.absoluteString]; Self.lock.unlock()
        if let target = stored?.redirect.flatMap(URL.init(string:)) {
            let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": target.absoluteString])!
            // Like URLSession's own redirect handling, the next request keeps the original headers.
            var next = request
            next.url = target
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
            return
        }
        let route = stored ?? Route(status: 404)
        var headers = route.headers
        headers["Content-Length"] = String(route.body.count)
        let response = HTTPURLResponse(url: url, statusCode: route.status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !route.body.isEmpty { client?.urlProtocol(self, didLoad: route.body) }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
