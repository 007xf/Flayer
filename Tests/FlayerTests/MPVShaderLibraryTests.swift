import Foundation
import Testing
@testable import Flayer

@Suite("Flayer GLSL shader library", .serialized)
struct MPVShaderLibraryTests {
    @Test func catalogHasRealPortsAndPinnedOpenSourceFiles() throws {
        let entries = MPVShaderLibrary.entries
        #expect(entries.filter(\.isLocalPort).count == (CompatibilityPack.shaderPortsInstalled ? 34 : 20),
                "34 with the compatibility pack, the 20 shared ports (19 MPC-HC, 1 Flayer original) without")
        #expect(entries.filter { $0.kind == "local-metal-port" }.count == (CompatibilityPack.shaderPortsInstalled ? 14 : 0))
        #expect(entries.filter { $0.kind == "mpc-hc-port" }.count == 19)
        #expect(entries.filter { $0.kind == "flayer-original" }.map(\.id) == ["bt601To709"])
        #expect(Set(entries.map(\.id)).count == entries.count)
        #expect(entries.filter { !$0.isLocalPort }.count == 17, "Open-source and derived GLSL entries: the same in both editions")
        #expect(entries.filter { $0.kind == "open-source" }.count == 16 && entries.filter { $0.kind == "mpc-hc-derived" }.map(\.id) == ["sharpenComplexOutput"])
        for entry in entries {
            if entry.unsupportedReason != nil {
                do { _ = try MPVShaderLibrary.resolve(entry.id); Issue.record("Unsupported shader accepted") }
                catch is FlayerError { }
                continue
            }
            let file = try MPVShaderLibrary.resolve(entry.id)
            let text = try String(contentsOf: file, encoding: .utf8)
            #expect(text.contains("//!HOOK"))
            #expect(!text.contains("#include <metal_stdlib>"))
            if entry.isLocalPort { #expect(text.contains("vec4 hook()")) }
        }
        for preset in MPVShaderLibrary.presets {
            for id in preset.shaderIDs { _ = try MPVShaderLibrary.resolve(id) }
        }
    }
    @Test func patchedFilesCarryANoticeAndThirdPartyEntriesNameTheirLicenceText() throws {
        for entry in MPVShaderLibrary.entries where entry.unsupportedReason == nil {
            let text = try String(contentsOf: MPVShaderLibrary.resolve(entry.id), encoding: .utf8)
            if entry.kind == "open-source" || entry.kind == "mpc-hc-derived", let source = entry.sourceSHA256, source != entry.sha256 {
                #expect(text.contains("Modified by Flayer"), "\(entry.id) differs from its upstream file and needs a modification notice")
                #expect(entry.patches?.isEmpty == false, "\(entry.id) is patched and must say how")
            }
            if entry.kind == "open-source" || entry.kind == "mpc-hc-derived" {
                let named = try #require(entry.licenseText, "\(entry.id) must name its licence text")
                if !named.hasPrefix("in-file") {
                    let root = try #require(MPVShaderLibrary.bundledRoot)
                    #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent(named).path), "\(entry.id): \(named) is not bundled")
                }
            }
        }
    }
    @Test func traversalAndSymlinkEscapesAreRejected() throws {
        for invalid in ["../invert", "/invert", "x\\y", "", "x.glsl", "$(bad)"] {
            do { _ = try MPVShaderLibrary.resolve(invalid); Issue.record("Invalid shader id accepted") }
            catch is FlayerError { }
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let outside = directory.appendingPathComponent("outside.glsl")
        try "//!HOOK MAIN\n//!BIND HOOKED\nvec4 hook(){return HOOKED_tex(HOOKED_pos);}".write(to: outside, atomically: true, encoding: .utf8)
        let controlled = directory.appendingPathComponent("controlled")
        try FileManager.default.createDirectory(at: controlled, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: controlled.appendingPathComponent("escaped.glsl"), withDestinationURL: outside)
        do { _ = try MPVShaderLibrary.resolve("escaped", userRoot: controlled); Issue.record("Symlink escaped shader root") }
        catch is FlayerError { }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FLAYER_RUN_SHADER_TEST"] == "1" && MPVBackend.defaultLibraryCandidates.contains { FileManager.default.fileExists(atPath: $0) }))
    func everyBundledShaderCompilesAndExecutesInActualMPVOpenGL() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerShaders-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let movie = directory.appendingPathComponent("01 source.mkv")
        let generator = Process(); generator.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        generator.arguments = ["-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i", "testsrc2=s=320x180:r=24:d=3", "-c:v", "libx264", movie.path]
        generator.standardOutput = FileHandle.nullDevice; generator.standardError = FileHandle.nullDevice
        try generator.run(); generator.waitUntilExit(); #expect(generator.terminationStatus == 0)
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL))
        let renderer = backend.renderer
        let servicing = Task.detached {
            while !Task.isCancelled {
                if renderer.needsFrame() { _ = try? renderer.readFrame(width: 640, height: 360) }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        do {
            try await backend.load(url: movie, autoplay: false); try await backend.waitUntilReady()
            let deadline = Date().addingTimeInterval(3)
            var original = try renderer.readFrame(width: 640, height: 360)
            while !original.rgba.contains(where: { $0 > 20 && $0 < 230 }) && Date() < deadline {
                try await Task.sleep(nanoseconds: 20_000_000); original = try renderer.readFrame(width: 640, height: 360)
            }
            servicing.cancel(); await servicing.value
            // Prove diagnostics detect a real compiler failure rather than always
            // returning zero while mpv silently falls back to the unfiltered frame.
            let invalidShader = directory.appendingPathComponent("02 invalid.glsl")
            try "//!HOOK MAIN\n//!BIND HOOKED\n//!DESC Flayer invalid compiler probe\nvec4 hook(){ invalid syntax; }\n".write(to: invalidShader, atomically: true, encoding: .utf8)
            try await backend.startShaderDiagnostics(expectedPass: "Flayer invalid compiler probe")
            try await backend.setStringListProperty("glsl-shaders", values: [invalidShader.path])
            _ = try renderer.readFrame(width: 640, height: 360)
            let negativeDeadline = Date().addingTimeInterval(2)
            while (await backend.shaderDiagnostics()).errors == 0 && Date() < negativeDeadline {
                _ = try renderer.readFrame(width: 640, height: 360)
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            #expect((await backend.shaderDiagnostics()).errors > 0, "Deliberately invalid GLSL must be detected")
            var report: [[String: Any]] = []
            var compiledBodies = Set<String>()
            let selectedIDs = ProcessInfo.processInfo.environment["FLAYER_SHADER_TEST_IDS"].map { Set($0.split(separator: ",").map(String.init)) }
            for entry in MPVShaderLibrary.entries where selectedIDs?.contains(entry.id) ?? true {
                if let reason = entry.unsupportedReason {
                    do { _ = try MPVShaderLibrary.resolve(entry.id); Issue.record("Unsupported shader accepted") }
                    catch is FlayerError { }
                    report.append(["id": entry.id, "status": "unsupported", "reason": reason, "sha256": entry.sha256])
                    continue
                }
                let url = try MPVShaderLibrary.resolve(entry.id)
                let source = try String(contentsOf: url, encoding: .utf8)
                let declared = source.components(separatedBy: .newlines).first { $0.hasPrefix("//!DESC ") }.map { String($0.dropFirst(8)) }
                try await backend.startShaderDiagnostics(expectedPass: declared)
                try await backend.setStringListProperty("glsl-shaders", values: [url.path])
                // Some shaders run only inside a range of output/native ratios (source 320x180).
                let size: (Int, Int) = ["ssimDownscaler": (160, 90), "anime4kAutoDownscalePreX2": (480, 270),
                                        "anime4kAutoDownscalePreX4": (800, 450)][entry.id] ?? (640, 360)
                let targetWidth = size.0, targetHeight = size.1
                var frame = try renderer.readFrame(width: targetWidth, height: targetHeight)
                let compileDeadline = Date().addingTimeInterval(2)
                var diagnostics = await backend.shaderDiagnostics()
                repeat {
                    frame = try renderer.readFrame(width: targetWidth, height: targetHeight)
                    diagnostics = await backend.shaderDiagnostics()
                    if diagnostics.compiledShaders > 0 || diagnostics.errors > 0 { break }
                    try await Task.sleep(nanoseconds: 20_000_000)
                } while Date() < compileDeadline
                let executed = diagnostics.compiledShaders > 0
                if ProcessInfo.processInfo.environment["FLAYER_SHADER_DIAGNOSE"] == "1" { print("SHADER", entry.id, "PASSES", diagnostics.compiledShaders, "ERRORS", diagnostics.errors) }
                // mpv keeps compiled programs: a file whose GLSL body equals one compiled earlier in this run
                // (the AutoDownscalePre pair differs only in directives) is served from that cache.
                let body = source.components(separatedBy: .newlines).filter { !$0.hasPrefix("//") }.joined(separator: "\n")
                let cachedTwin = compiledBodies.contains(body)
                if executed { compiledBodies.insert(body) }
                #expect(executed || cachedTwin, "Actual native GPU compiler must process \(entry.id), not silently ignore it")
                if !executed && cachedTwin {
                    // A cache-served program must still have changed pixels: compare with the same size rendered without shaders.
                    try await backend.setStringListProperty("glsl-shaders", values: [])
                    var unshaded = try renderer.readFrame(width: targetWidth, height: targetHeight)
                    for _ in 0..<5 { try await Task.sleep(nanoseconds: 20_000_000); unshaded = try renderer.readFrame(width: targetWidth, height: targetHeight) }
                    #expect(changedBytes(unshaded.rgba, frame.rgba) > 0, "\(entry.id) was served from the program cache but did not change the picture")
                }
                #expect(diagnostics.errors == 0, "Native GPU compiler/render errors for \(entry.id)")
                let changed = changedBytes(original.rgba, frame.rgba)
                report.append(["id": entry.id, "status": "compiled-and-rendered", "nativeCompilationObserved": executed, "compiledShaders": diagnostics.compiledShaders,
                               "nativeErrors": diagnostics.errors, "changedBytes": changed, "width": targetWidth, "height": targetHeight,
                               "sha256": entry.sha256, "kind": entry.kind, "license": entry.license])
                if entry.id == "invert" || entry.id == "grayscale" || entry.id == "flipH" {
                    #expect(changed > 1000, "\(entry.id) must materially change rendered pixels")
                    if let root = ProcessInfo.processInfo.environment["FLAYER_MPV_ARTIFACT_DIR"] {
                        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
                        try frame.writePNG(to: URL(fileURLWithPath: root).appendingPathComponent("B5 " + entry.id + "实帧.png"))
                    }
                }
            }
            try await backend.startShaderDiagnostics(expectedPass: nil)
            try await backend.setStringListProperty("glsl-shaders", values: [])
            if let root = ProcessInfo.processInfo.environment["FLAYER_MPV_ARTIFACT_DIR"] {
                let output = URL(fileURLWithPath: root)
                try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                try original.writePNG(to: output.appendingPathComponent("B5 原画对照.png"))
                try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
                    .write(to: output.appendingPathComponent("B5 GLSL真实渲染记录.json"), options: .atomic)
            }
            servicing.cancel(); await servicing.value; await backend.close()
        } catch { servicing.cancel(); await servicing.value; await backend.close(); throw error }
    }

    private func allStrings(_ value: MPVPropertyValue) -> [String] {
        switch value {
        case .string(let text): return [text]
        case .array(let values): return values.flatMap(allStrings)
        case .object(let values): return values.values.flatMap(allStrings)
        default: return []
        }
    }
    private func changedBytes(_ a: Data, _ b: Data) -> Int {
        zip(a,b).reduce(0) { $0 + (abs(Int($1.0) - Int($1.1)) > 2 ? 1 : 0) }
    }
}
