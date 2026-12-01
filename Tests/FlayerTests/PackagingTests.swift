import CryptoKit
import Foundation
import Testing
@testable import Flayer

/// The packaging gates that fail before anything is built, the pinned licence texts and the command catalog of the edition.
@Suite("Packaging rules", .serialized)
struct PackagingTests {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    /// The full tree has the development folders; the public export does not.
    private static let isFullTree = FileManager.default.fileExists(atPath: root.appendingPathComponent("docs/Flayer").path)

    private func run(_ executable: String, _ arguments: [String], environment: [String: String]? = nil) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = Self.root
        if let environment { process.environment = environment }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    private var python: String? {
        FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") ? "/usr/bin/python3" : nil
    }

    private func packager(_ arguments: [String]) throws -> (status: Int32, output: String)? {
        guard let python else { return nil }
        // No libmpv location in the environment: the script must not find one on its own.
        return try run(python, ["-I", Self.root.appendingPathComponent("scripts/package-flayer.py").path] + arguments,
                       environment: ["PATH": "/usr/bin:/bin", "HOME": NSTemporaryDirectory()])
    }

    @Test func packagingNeedsThePatchedLibmpvAndNeverFallsBackToAnInstalledOne() throws {
        guard let result = try packager(["--no-build", "--development-use-installed-homebrew", "--edition", Self.isFullTree ? "full" : "public"]) else { return }
        #expect(result.status != 0)
        #expect(result.output.contains("the patched libmpv is required"), "\(result.output)")
        #expect(result.output.contains("No installed libmpv is ever used"))
    }

    @Test func aTreeOfTheOtherEditionIsRefusedBeforeAnythingIsBuilt() throws {
        let other = Self.isFullTree ? "public" : "full"
        guard let result = try packager(["--no-build", "--development-use-installed-homebrew", "--edition", other]) else { return }
        #expect(result.status != 0)
        #expect(result.output.contains("refusing to package the \(other) edition from this tree"), "\(result.output)")
    }

    @Test func aReleaseNeedsARuntimePrefixAndAClaimedMinimum() throws {
        let edition = Self.isFullTree ? "full" : "public"
        // Neither source of libraries: refused, so nothing can fall back to the installed Homebrew.
        if let none = try packager(["--no-build", "--edition", edition]) {
            #expect(none.status != 0 && none.output.contains("exactly one of --runtime-prefix"), "\(none.output)")
        }
        if let both = try packager(["--no-build", "--edition", edition, "--runtime-prefix", "/nonexistent", "--development-use-installed-homebrew"]) {
            #expect(both.status != 0 && both.output.contains("exactly one of --runtime-prefix"), "\(both.output)")
        }
        if let unclaimed = try packager(["--no-build", "--edition", edition, "--runtime-prefix", "/nonexistent", "--whisper-build", "/nonexistent"]) {
            #expect(unclaimed.status != 0 && unclaimed.output.contains("--minimum-macos is required"), "\(unclaimed.output)")
        }
        if let missing = try packager(["--no-build", "--edition", edition, "--runtime-prefix", "/nonexistent", "--whisper-build", "/nonexistent", "--minimum-macos", "15.0"]) {
            #expect(missing.status != 0 && missing.output.contains("does not verify"), "\(missing.output)")
        }
        // A release also carries whisper-cli: the option is required with --runtime-prefix (the prefix and the claim are not looked at first).
        if let noWhisper = try packager(["--no-build", "--edition", edition, "--runtime-prefix", "/nonexistent", "--minimum-macos", "15.0"]) {
            #expect(noWhisper.status != 0 && noWhisper.output.contains("--whisper-build DIR is required"), "\(noWhisper.output)")
        }
    }

    @Test func theRuntimeLibraryAndMachOAuditScriptsPassTheirUnitTests() throws {
        guard let python else { return }
        let result = try run(python, ["-I", Self.root.appendingPathComponent("scripts/tests/test_runtime_libraries.py").path])
        #expect(result.status == 0, "\(result.output)")
        #expect(result.output.contains("OK"), "\(result.output)")
    }

    @Test func theFFmpegBuildAndTheReleaseRecordChecksPassTheirUnitTests() throws {
        guard let python else { return }
        for name in ["test_ffmpeg_build.py", "test_release_records.py"] {
            let result = try run(python, ["-I", Self.root.appendingPathComponent("scripts/tests/" + name).path])
            #expect(result.status == 0, "\(name): \(result.output)")
            #expect(result.output.contains("OK"), "\(name): \(result.output)")
        }
    }

    @Test func theReleaseClaimsMacOS15OnAppleSiliconAndSaysWhatWasTested() throws {
        let stubs = Self.root.appendingPathComponent("scripts/public-export-stubs").path
        let inFullTree = FileManager.default.fileExists(atPath: stubs)  // an export has the public documents at its root instead
        if inFullTree {
            // The full tree's own README.md is one document in both languages. An export replaces it with the English public
            // README, which carries no Chinese sentence and is checked below.
            let readme = "README.md"
            let text = try String(contentsOf: Self.root.appendingPathComponent(readme), encoding: .utf8)
            #expect(text.contains("macOS 15.0 or later"), "\(readme)")
            #expect(text.contains("macOS 15.0 及以上"), "\(readme)")
            #expect(text.contains("macOS 27.2"), "\(readme) must say where the application was run")
            #expect(!text.contains("needs macOS 27.2 or later"), "\(readme)")
        }
        // The public edition's README.md and README.zh-CN.md (the export puts them at its root; package-flayer.py looks for the English
        // phrase in README.md and the Chinese phrase in README.zh-CN.md, each document in its own language).
        let english = try String(contentsOf: Self.root.appendingPathComponent(inFullTree ? "scripts/public-export-stubs/README.md" : "README.md"), encoding: .utf8)
        let chinese = try String(contentsOf: Self.root.appendingPathComponent(inFullTree ? "scripts/public-export-stubs/README.zh-CN.md" : "README.zh-CN.md"), encoding: .utf8)
        #expect(english.contains("macOS 15.0 or later") && english.contains("macOS 27.2"))
        #expect(!english.contains("及以上"), "the English document carries no Chinese sentence")
        #expect(!english.contains("needs macOS 27.2 or later"))
        #expect(chinese.contains("macOS 15.0 及以上") && chinese.contains("macOS 27.2") && !chinese.contains("需要 macOS 27.2"))
        // Every picture the two documents name exists; the English one names only docs/images/en, the Chinese one only docs/images/zh-Hans.
        let pattern = try NSRegularExpression(pattern: "docs/images/[A-Za-z0-9_./-]+")
        for (name, text, language, other) in [("README.md", english, "en", "zh-Hans"), ("README.zh-CN.md", chinese, "zh-Hans", "en")] {
            let paths = pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { Range($0.range, in: text).map { String(text[$0]) } }
            #expect(!paths.isEmpty, "\(name)")
            for path in paths {
                #expect(FileManager.default.fileExists(atPath: Self.root.appendingPathComponent(path).path), "\(name) names a missing picture: \(path)")
                #expect(path.hasPrefix("docs/images/\(language)/"), "\(name) names a picture of another language: \(path)")
            }
            #expect(!text.contains("docs/images/\(other)/"), "\(name)")
        }
        let record = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: Self.root.appendingPathComponent("third_party/homebrew-formulae.json"))) as? [String: Any])
        let formulae = try #require(record["formulae"] as? [String: [String: Any]])
        for (name, item) in formulae {
            let bottle = try #require(item["bottle"] as? [String: String], "\(name) needs its bottle")
            #expect(bottle["tag"] == "arm64_sequoia" && bottle["sha256"]?.count == 64 && bottle["url"]?.hasSuffix(bottle["sha256"] ?? "?") == true, "\(name)")
        }
        #expect((record["runtimeRoots"] as? [String])?.isEmpty == false)
    }

    @Test func theSourceBuiltFFmpegIsRecordedWithItsSourceItsConfigureLineAndLibmysofa() throws {
        let record = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: Self.root.appendingPathComponent("third_party/homebrew-formulae.json"))) as? [String: Any])
        let formulae = try #require(record["formulae"] as? [String: Any])
        #expect(formulae["ffmpeg"] == nil, "FFmpeg is no longer a bottle")
        let built = try #require(record["sourceBuilt"] as? [String: [String: Any]])
        let ffmpeg = try #require(built["ffmpeg"])
        let hex = Set("0123456789abcdef")
        let digest = ffmpeg["sourceSHA256"] as? String ?? ""
        #expect(digest.count == 64 && digest.allSatisfy { hex.contains($0) })
        #expect((ffmpeg["source"] as? String)?.hasPrefix("https://ffmpeg.org/releases/") == true)
        #expect((ffmpeg["version"] as? String)?.hasPrefix("9.0.2_") == true && ffmpeg["upstreamVersion"] as? String == "9.0.2")
        let configure = try #require(ffmpeg["configure"] as? [String])
        #expect(configure.contains("--enable-libmysofa") && configure.contains("--enable-gpl") && configure.contains("--enable-version3"))
        #expect(!configure.contains("--enable-nonfree"))
        #expect(configure.allSatisfy { !$0.contains("/" + "Users/") && !$0.contains("/opt/homebrew") })
        let embedded = try #require(ffmpeg["embedded"] as? [[String: Any]])
        let mysofa = try #require(embedded.first { $0["name"] as? String == "libmysofa" })
        #expect(mysofa["version"] as? String == "1.3.5")
        #expect((mysofa["sourceSHA256"] as? String)?.count == 64 && (mysofa["sourceCommit"] as? String)?.count == 40)
        #expect((mysofa["source"] as? String)?.hasPrefix("https://github.com/hoene/libmysofa/") == true)
        #expect((ffmpeg["requiredFilters"] as? [String]) == ["sofalizer"])
        let differences = (ffmpeg["deviationsFromBottle"] as? [String] ?? []).joined(separator: " ")
        #expect(differences.contains("yadif_videotoolbox") && differences.contains("Metal"), "the missing Metal filter is recorded")
        let basis = try #require(ffmpeg["recipeBasis"] as? [String: Any])
        #expect((basis["tapRevision"] as? String)?.count == 40)
    }

    @Test func theSurroundDataFileMatchesItsRecordAndCarriesItsLicenceAndAttribution() throws {
        let folder = Self.root.appendingPathComponent("third_party/audio-data")
        let index = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("index.json"))) as? [String: Any])
        let files = try #require(index["files"] as? [[String: Any]])
        #expect(files.count == 1)
        let entry = try #require(files.first)
        func digest(_ name: String) throws -> (String, Int) {
            let data = try Data(contentsOf: folder.appendingPathComponent(name))
            return (SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(), data.count)
        }
        let data = try digest(try #require(entry["file"] as? String))
        #expect(data.0 == entry["sha256"] as? String && data.1 == entry["bytes"] as? Int)
        #expect(entry["file"] as? String == "SADIE-II-D1-KU100-48k-subset.sofa", "the application looks for exactly this name")
        let licence = try digest(try #require(entry["licenceFile"] as? String))
        #expect(licence.0 == entry["licenceFileSHA256"] as? String && licence.0 == "49bbe9114e49214df2ccc324cb3ac8d1d1aa1c3a0947f94c286765e86647b32e")
        #expect(entry["licence"] as? String == "Apache-2.0" && entry["modified"] as? Bool == true)
        #expect((entry["copyright"] as? String)?.contains("University of York") == true)
        #expect((entry["modification"] as? String)?.contains("193 of its 8802") == true)
        let source = try #require(entry["source"] as? [String: Any])
        #expect(source["doi"] as? String == "10.5281/zenodo.12092466" && (source["recordURL"] as? String)?.hasPrefix("https://zenodo.org/") == true)
        #expect((source["memberSHA256"] as? String)?.count == 64 && (source["archiveSHA256"] as? String)?.count == 64)
        let attribution = (index["attribution"] as? [String] ?? []).joined(separator: "\n")
        for needle in ["This product includes data developed at The Audio Lab, University of York, UK.", "University of York", "Apache License, Version 2.0", "10.5281/zenodo.12092466", "modified copy", "\"AS IS\""] {
            #expect(attribution.contains(needle), "\(needle)")
        }
        // A SOFA file is HDF5: it starts with the HDF5 signature.
        let head = try Data(contentsOf: folder.appendingPathComponent("SADIE-II-D1-KU100-48k-subset.sofa")).prefix(8)
        #expect(Array(head) == [0x89, 0x48, 0x44, 0x46, 0x0d, 0x0a, 0x1a, 0x0a])
    }

    @Test func theEditionMustBeNamed() throws {
        guard let result = try packager(["--no-build"]) else { return }
        #expect(result.status != 0 && result.output.contains("--edition"))
    }

    @Test func everyPinnedLicenceTextMatchesItsRecordedChecksum() throws {
        let folder = Self.root.appendingPathComponent("third_party/licenses")
        let index = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("index.json"))) as? [String: Any])
        let entries = (index["texts"] as? [[String: Any]] ?? []) + (index["helperTexts"] as? [[String: Any]] ?? []) + (index["fontTexts"] as? [[String: Any]] ?? [])
        // The exact list: a text that disappears or appears without this line changing is a failure. ncurses left it with
        // the helpers that are frozen on the project's own CPython (the system library is used; nothing of ncurses is bundled).
        #expect(Set(entries.compactMap { $0["file"] as? String }) == [
            "gettext-1.0-libintl-LGPL-2.1.txt", "svt-av1-4.3.0-PATENTS.md", "libvpx-1.17.0-PATENTS.txt", "dav1d-1.5.4-PATENTS.txt",
            "shaderc-2026.4-glslang-LICENSE.txt", "shaderc-2026.4-SPIRV-Tools-LICENSE.txt",
            "libmysofa-1.3.5-LICENSE.txt", "libmysofa-1.3.5-speex-resampler.txt", "libmysofa-1.3.5-speex-xiph.txt", "libmysofa-1.3.5-kdtree.txt",
            "helper-openssl-3.5.9-LICENSE.txt", "helper-meriyah-6.1.4-LICENSE.md", "helper-astring-1.9.0-LICENSE.txt",
            "fraunces-OFL-1.1.txt",
        ])
        #expect(entries.count == 14, "no file is listed twice")
        #expect((index["fontTexts"] as? [[String: Any]])?.first?["component"] as? String == "Fraunces", "the wordmark's font licence is recorded")
        for entry in entries {
            let file = try #require(entry["file"] as? String), expected = try #require(entry["sha256"] as? String)
            let data = try Data(contentsOf: folder.appendingPathComponent(file))
            #expect(data.count > 500, "\(file)")
            #expect(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == expected, "\(file)")
            #expect((entry["sourceURL"] as? String)?.hasPrefix("https://") == true, "\(file) needs its source address")
        }
        let required = try #require(index["requiredOwnFiles"] as? [String: [String]])
        #expect(Set(required.keys) == ["ffmpeg", "glib", "libunibreak", "pcre2"])
        #expect(required["ffmpeg"] == ["COPYING.GPLv3"], "the GPL text must be in the FFmpeg package")
        let mysofa = (index["texts"] as? [[String: Any]] ?? []).filter { ($0["file"] as? String)?.hasPrefix("libmysofa-1.3.5-") == true }
        #expect(mysofa.count == 4, "the four libmysofa notices are pinned")
        #expect(mysofa.allSatisfy { $0["component"] as? String == "ffmpeg" && $0["version"] as? String == "9.0.2" })
        #expect(Set(mysofa.compactMap { $0["dest"] as? String }) == ["LICENSE-libmysofa.txt", "LICENSE-libmysofa-speex-resampler.txt", "LICENSE-libmysofa-speex-xiph.txt", "LICENSE-libmysofa-kdtree.txt"])
        #expect(mysofa.first { $0["file"] as? String == "libmysofa-1.3.5-LICENSE.txt" }?["sha256"] as? String == "9c8713ccc5d6d93d20c7a1cfcb876e64baf551bfbe67faa4e60d39cda9ffd023")
    }

    @Test func theHomebrewRecordDescribesThisReleaseAndTheSourcesTableIsGeneratedFromIt() throws {
        let data = try Data(contentsOf: Self.root.appendingPathComponent("third_party/homebrew-formulae.json"))
        let record = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(record["release"] as? String == AppInfo.version)
        let formulae = try #require(record["formulae"] as? [String: [String: Any]])
        #expect(formulae.count >= 35)
        let hex = Set("0123456789abcdef")
        for (name, item) in formulae {
            let revision = item["tapRevision"] as? String ?? ""
            #expect(revision.count == 40 && revision.allSatisfy { hex.contains($0) } && revision != String(repeating: "0", count: 40), "\(name) needs the homebrew-core revision of its formula")
            #expect((item["version"] as? String)?.isEmpty == false && (item["source"] as? String)?.hasPrefix("https://") == true, "\(name)")
            #expect(["GPL", "LGPL", "permissive"].contains(item["licenceClass"] as? String ?? ""), "\(name)")
        }
        for patched in ["glib", "libb2", "libvpx", "mujs"] {
            #expect((formulae[patched]?["patches"] as? [String])?.isEmpty == false, "\(patched): its formula applies patches that the table must list")
        }
        #expect(formulae["x264"]?["sourceRevision"] is String, "x264 is a git checkout; the table must name the commit")
        if let python {
            let result = try run(python, ["-I", Self.root.appendingPathComponent("scripts/generate-sources-table.py").path, "--check"])
            #expect(result.status == 0, "\(result.output)")
        }
    }

    @Test(.enabled(if: isFullTree))
    func theFinishedBundleExemptionsAreSingleHelperFilesWithAReason() throws {
        let data = try Data(contentsOf: Self.root.appendingPathComponent("scripts/public-export.json"))
        let config = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let exempt = try #require(config["bundle_exempt"] as? [String: String])
        for (pattern, reason) in exempt where pattern != "comment" {
            #expect(pattern.hasPrefix("Contents/Helpers/FlayerYTDLP.app/") || pattern.hasPrefix("Contents/Helpers/FlayerStreamlink.app/"), "\(pattern) is not a file of a helper program")
            #expect(!pattern.contains("**") && !pattern.hasSuffix("/*") && reason.count > 20, "\(pattern) must name one file and say why")
        }
    }

    @Test func theScriptsParseAndTheDiskImageScriptIsExecutable() throws {
        if let python {
            let source = Self.root.appendingPathComponent("scripts/package-flayer.py").path
            let result = try run(python, ["-I", "-c", "import ast,sys; ast.parse(open(sys.argv[1], encoding='utf-8').read())", source])
            #expect(result.status == 0, "\(result.output)")
        }
        let script = Self.root.appendingPathComponent("scripts/make-dmg.sh")
        #expect(FileManager.default.isExecutableFile(atPath: script.path))
        let syntax = try run("/bin/bash", ["-n", script.path])
        #expect(syntax.status == 0, "\(syntax.output)")
    }

    @Test func theCommandCatalogKeepsItsStatisticsInEveryEdition() throws {
        let catalog = try CommandCatalog()
        #expect(catalog.records.count == 811)
        let counts = Dictionary(grouping: catalog.records, by: \.availability).mapValues(\.count)
        #expect(counts["implemented"] == 532 && counts["partial"] == 175 && counts["notApplicable"] == 104)
        #expect(catalog.records.allSatisfy { !$0.evidence.isEmpty })
    }

    @Test(.enabled(if: !isFullTree))
    func theExportedCommandCatalogNamesNoDevelopmentFiles() throws {
        let data = try Data(contentsOf: Self.root.appendingPathComponent("Sources/Flayer/Resources/CommandCatalog/commands.json"))
        let text = String(decoding: data, as: UTF8.self)
        for needle in ["docs/Flayer", "Resources/Language", ".ini", "scripts/", "results.json"] {
            #expect(!text.contains(needle), "the exported command catalog still names \(needle)")
        }
        let document = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect((document["sources"] as? [Any])?.isEmpty == true)
        let kinds = Set((document["commands"] as? [[String: Any]] ?? []).flatMap { ($0["evidence"] as? [[String: Any]] ?? []).compactMap { $0["kind"] as? String } })
        #expect(kinds == ["test", "source"])
    }
}

@Suite("Release metadata key packaging")
struct ReleaseMetadataKeyPackagingTests {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// The localization packaging tests (`test_l10n_packaging.py`) run here too; they use temporary directories only.
    /// `--embed-release-metadata-key` reads the release key only when given, through an injected runner in the unit tests and a
    /// fake `security` program in the script-level ones; the export guard refuses a key in the tree. No Keychain is read.
    @Test func theReleaseKeyOptionAndTheExportGuardPassTheirUnitTests() throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") else { return }
        // The export-guard tests exist in the full tree only (the export script is not published).
        for name in ["test_release_metadata_key.py", "test_export_guard.py", "test_l10n_packaging.py"] {
            let script = Self.root.appendingPathComponent("scripts/tests/" + name)
            guard FileManager.default.fileExists(atPath: script.path) else { continue }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = ["-I", script.path]
            process.currentDirectoryURL = Self.root
            process.environment = ["PATH": "/usr/bin:/bin", "HOME": NSTemporaryDirectory()]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let output = String(decoding: data, as: UTF8.self)
            #expect(process.terminationStatus == 0, "\(name): \(output)")
            #expect(output.contains("OK"), "\(name): \(output)")
        }
    }
}
