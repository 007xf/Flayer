import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import Flayer

@Suite("backend shade argument parsing")
struct ShadeCommandParsingTests {
    private func parse(_ arguments: [String]) throws -> ShadeCommand.Request { try ShadeCommand.parse(arguments) }
    private let base = ["--input", "/tmp/in.mp4", "--size", "640x360"]

    @Test func optionAllowlistRejectsEverythingElse() throws {
        for key in ShadeCommand.allowedOptions {
            let request = try parse(base + ["--option", "\(key)=no"])
            #expect(request.options == [.init(key: key, value: "no")])
        }
        for rejected in ["hwdec=auto", "glsl-shaders=/etc/passwd", "vo=gpu", "scripts=x.lua", "icc-profile-auto=yes", "Scale=bilinear", "=x"] {
            #expect(throws: ShadeCommand.Failure.self) { try parse(base + ["--option", rejected]) }
        }
        #expect(throws: ShadeCommand.Failure.self) { try parse(base + ["--option", "scale"] ) }
        #expect(throws: ShadeCommand.Failure.self) { try parse(base + ["--option", "scale="]) }
        #expect(throws: ShadeCommand.Failure.self) { try parse(base + ["--option", "scale=a b"]) }
        #expect(throws: ShadeCommand.Failure.self) { try parse(base + ["--option", "scale=bilinear;quit"]) }
        #expect(throws: ShadeCommand.Failure.self) { try parse(base + ["--option", "scale=bilinear", "--option", "scale=lanczos"]) }
    }

    @Test func sizeParsing() throws {
        let size = try ShadeCommand.parseSize("1920x1080")
        #expect(size.width == 1920 && size.height == 1080)
        let upper = try ShadeCommand.parseSize("3840X2160")
        #expect(upper.width == 3840 && upper.height == 2160)
        for bad in ["", "1920", "1920x", "x1080", "0x10", "10x0", "-1x10", "1x2x3", "axb", "8193x10", "10x8193", "1e3x10", "１２x10"] {
            #expect(throws: ShadeCommand.Failure.self) { try ShadeCommand.parseSize(bad) }
        }
        #expect(throws: ShadeCommand.Failure.self) { try parse(["--input", "/tmp/in.mp4", "--size", "640"]) }
    }

    @Test func shadersAndOptionsAreRepeatableAndKeepTheirOrder() throws {
        let request = try parse(base + ["--shader", "anime4kClamp", "--option", "scale=ewa_lanczossharp", "--shader", "/abs/custom.glsl",
                                        "--option", "scale-antiring=0.6", "--shader", "anime4kUpscaleM", "--seek", "1.5", "--frames", "60", "--out", "/tmp/o.png"])
        #expect(request.shaders == ["anime4kClamp", "/abs/custom.glsl", "anime4kUpscaleM"])
        #expect(request.options.map(\.key) == ["scale", "scale-antiring"])
        #expect(request.seek == 1.5 && request.frames == 60 && request.out == "/tmp/o.png")
        #expect(request.width == 640 && request.height == 360 && request.input == "/tmp/in.mp4")
        // The same shader twice is a valid chain.
        #expect(try parse(base + ["--shader", "invert", "--shader", "invert"]).shaders == ["invert", "invert"])
    }

    @Test func otherArgumentsAreValidated() throws {
        let defaults = try parse(base)
        #expect(defaults.frames == 1 && defaults.seek == 0 && defaults.shaders.isEmpty && defaults.out == nil)
        #expect(throws: ShadeCommand.Failure.self) { try parse(["--size", "640x360"]) }                 // no input
        #expect(throws: ShadeCommand.Failure.self) { try parse(["--input", "/tmp/in.mp4"]) }            // no size
        #expect(throws: ShadeCommand.Failure.self) { try parse(base + ["--frames", "0"]) }
        #expect(throws: ShadeCommand.Failure.self) { try parse(base + ["--frames", "abc"]) }
        #expect(throws: ShadeCommand.Failure.self) { try parse(base + ["--seek", "-1"]) }
        #expect(throws: ShadeCommand.Failure.self) { try parse(base + ["--seek", "nan"]) }
        #expect(throws: ShadeCommand.Failure.self) { try parse(base + ["--bogus", "1"]) }
        #expect(throws: ShadeCommand.Failure.self) { try parse(base + ["--size", "1x1"]) }              // duplicate
        #expect(throws: ShadeCommand.Failure.self) { try parse(base + ["--shader"]) }                   // missing value
    }

    @Test func hwdecFlagAcceptsOnlyNoAndAuto() throws {
        #expect(try parse(base).hwdec == "no")
        #expect(try parse(base + ["--hwdec", "auto"]).hwdec == "auto")
        #expect(try parse(base + ["--hwdec", "no"]).hwdec == "no")
        for bad in ["videotoolbox", "yes", "", "AUTO", "auto-copy"] {
            #expect(throws: ShadeCommand.Failure.self) { try parse(base + ["--hwdec", bad]) }
        }
        #expect(throws: ShadeCommand.Failure.self) { try parse(base + ["--hwdec", "no", "--hwdec", "auto"]) }
        // hwdec stays out of the generic option allowlist.
        #expect(throws: ShadeCommand.Failure.self) { try parse(base + ["--option", "hwdec=auto"]) }
    }

    @Test func shaderPathsMustBeAbsoluteExistingGLSLFiles() throws {
        #expect(throws: ShadeCommand.Failure.self) { try ShadeCommand.resolveShaders(["relative/custom.glsl"]) }
        #expect(throws: ShadeCommand.Failure.self) { try ShadeCommand.resolveShaders(["/no/such/flayer/custom.glsl"]) }
        #expect(throws: ShadeCommand.Failure.self) { try ShadeCommand.resolveShaders(["/etc/hosts"]) }
        #expect(throws: ShadeCommand.Failure.self) { try ShadeCommand.resolveShaders(["noSuchBundledShader"]) }
        let urls = try ShadeCommand.resolveShaders(["invert"])
        #expect(urls.map(\.lastPathComponent) == ["invert.glsl"])
    }
}

@Suite("backend shade rendering", .serialized)
struct ShadeCommandRenderTests {
    private func rgba(of url: URL) throws -> [UInt8] {
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = try #require(CGContext(data: &bytes, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return bytes
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FLAYER_RUN_SHADER_TEST"] == "1" && MPVBackend.defaultLibraryCandidates.contains { FileManager.default.fileExists(atPath: $0) }))
    func shadePathCompilesInvertAndChangesThePixels() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerShade-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let movie = directory.appendingPathComponent("source.mkv")
        let generator = Process(); generator.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        generator.arguments = ["-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i", "testsrc2=s=320x180:r=24:d=3", "-c:v", "libx264", "-pix_fmt", "yuv420p", movie.path]
        generator.standardOutput = FileHandle.nullDevice; generator.standardError = FileHandle.nullDevice
        try generator.run(); generator.waitUntilExit(); #expect(generator.terminationStatus == 0)

        var plain = try ShadeCommand.parse(["--input", movie.path, "--size", "320x180", "--seek", "1", "--frames", "3",
                                            "--out", directory.appendingPathComponent("plain.png").path])
        let reference = try await ShadeCommand.render(plain)
        #expect(reference.errors.isEmpty)
        plain.shaders = ["invert"]; plain.out = directory.appendingPathComponent("invert.png").path
        let inverted = try await ShadeCommand.render(plain)
        #expect(inverted.passesCompiled >= 1)
        #expect(inverted.passesCompiled > reference.passesCompiled, "the shader's own passes must add to mpv's built-in ones")
        #expect(inverted.errors.isEmpty)
        #expect(inverted.json["shaders"] as? [String] == ["invert.glsl"])
        #expect(inverted.json["frames"] as? Int == 3)
        #expect(inverted.millisecondsAll.count == 3)
        #expect(inverted.firstFrameMilliseconds > 0)
        #expect(inverted.json["stillImage"] as? Bool == false)
        #expect(inverted.json["persistentTarget"] as? Bool == true)
        #expect(inverted.json["renderMillisecondsMean"] as? Double != nil)
        #expect(inverted.json["hwdecRequested"] as? String == "no")
        #expect(inverted.json["hwdecCurrent"] as? String == "no")

        // A chain that fails to compile reports errors and must not leave a (plausible but wrong) --out picture behind.
        let broken = directory.appendingPathComponent("broken.glsl")
        try "//!HOOK MAIN\n//!BIND HOOKED\n//!DESC broken\nvec4 hook(){ invalid syntax; }\n".write(to: broken, atomically: true, encoding: .utf8)
        var failing = plain
        failing.shaders = [broken.path]; failing.out = directory.appendingPathComponent("failed.png").path
        if let report = try? await ShadeCommand.render(failing) {
            #expect(!report.errors.isEmpty)
            #expect(report.json["out"] is NSNull)
        }
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("failed.png").path))

        let before = try rgba(of: directory.appendingPathComponent("plain.png"))
        let after = try rgba(of: directory.appendingPathComponent("invert.png"))
        #expect(before.count == after.count && before.count == 320 * 180 * 4)
        let changed = zip(before, after).reduce(0) { $0 + (abs(Int($1.0) - Int($1.1)) > 8 ? 1 : 0) }
        #expect(changed > 1000, "invert must materially change the rendered pixels")
    }
}
