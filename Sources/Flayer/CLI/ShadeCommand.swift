import Foundation

/// `backend shade`: renders frames of a local file through a chain of mpv GLSL shaders on the
/// offscreen OpenGL path, without any window, and reports compile counters and render timing.
/// It exists so that picture-quality and cost decisions about shader chains can be made from data.
public enum ShadeCommand {
    /// mpv options a measurement may vary. Everything else is rejected.
    public static let allowedOptions: [String] = [
        "scale", "cscale", "dscale", "scale-antiring", "cscale-antiring", "dscale-antiring",
        "deband", "deband-iterations", "deband-threshold", "deband-range", "deband-grain",
        "dither", "dither-depth", "sigmoid-upscaling", "correct-downscaling", "linear-downscaling",
        "tone-mapping",
    ]
    /// Applied unless overridden with `--option`, so repeated measurements are comparable.
    public static let deterministicDefaults: [(key: String, value: String)] = [("dither", "no"), ("icc-profile-auto", "no")]
    public static let maximumFrames = 10_000

    public struct Option: Equatable, Sendable {
        public let key: String
        public let value: String
        public init(key: String, value: String) { self.key = key; self.value = value }
    }

    public struct Request: Equatable, Sendable {
        public var input = ""
        public var shaders: [String] = []
        public var width = 0
        public var height = 0
        public var seek: Double = 0
        public var frames = 1
        public var options: [Option] = []
        public var out: String?
        /// `no` (software decode, the default) or `auto` (the player's VideoToolbox path, as when hardware decoding is enabled).
        public var hwdec = "no"
        public init() {}
    }

    public struct Failure: LocalizedError, Equatable {
        public let message: String
        public init(_ message: String) { self.message = message }
        public var errorDescription: String? { message }
    }

    // MARK: Argument parsing

    public static func parseSize(_ text: String) throws -> (width: Int, height: Int) {
        let parts = text.lowercased().split(separator: "x", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }),
              let width = Int(parts[0]), let height = Int(parts[1]), (1...8192).contains(width), (1...8192).contains(height) else {
            throw Failure("--size must be <W>x<H> with both values between 1 and 8192.")
        }
        return (width, height)
    }

    public static func parseOption(_ text: String) throws -> Option {
        guard let separator = text.firstIndex(of: "="), separator != text.startIndex else {
            throw Failure("--option must be key=value.")
        }
        let key = String(text[..<separator]), value = String(text[text.index(after: separator)...])
        guard allowedOptions.contains(key) else {
            throw Failure("mpv option '\(key)' is not allowed. Allowed: \(allowedOptions.joined(separator: ", ")).")
        }
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-")
        guard !value.isEmpty, value.utf8.count <= 64, value.unicodeScalars.allSatisfy(safe.contains) else {
            throw Failure("Value for --option \(key) must be 1 to 64 characters of letters, digits, '_', '.' or '-'.")
        }
        return Option(key: key, value: value)
    }

    /// `args` are the arguments after `backend shade`. Shaders and options are repeatable and keep their order.
    public static func parse(_ args: [String]) throws -> Request {
        var request = Request()
        var seen = Set<String>()
        var index = 0
        while index < args.count {
            guard args[index].hasPrefix("--"), index + 1 < args.count else { throw Failure("Options must use --name value pairs.") }
            let name = String(args[index].dropFirst(2)), value = args[index + 1]
            index += 2
            if name != "shader", name != "option" {
                guard seen.insert(name).inserted else { throw Failure("Duplicate option --\(name).") }
            }
            switch name {
            case "input": request.input = value
            case "shader":
                guard !value.isEmpty else { throw Failure("--shader needs a shader id or an absolute .glsl path.") }
                request.shaders.append(value)
            case "size": (request.width, request.height) = try parseSize(value)
            case "seek":
                guard let seconds = Double(value), seconds.isFinite, seconds >= 0 else { throw Failure("--seek must be a number of seconds, 0 or more.") }
                request.seek = seconds
            case "frames":
                guard let count = Int(value), (1...maximumFrames).contains(count) else { throw Failure("--frames must be between 1 and \(maximumFrames).") }
                request.frames = count
            case "option":
                let option = try parseOption(value)
                guard !request.options.contains(where: { $0.key == option.key }) else { throw Failure("Duplicate mpv option \(option.key).") }
                request.options.append(option)
            case "out": request.out = value
            case "hwdec":
                guard ["no", "auto"].contains(value) else { throw Failure("--hwdec must be 'no' or 'auto'.") }
                request.hwdec = value
            default: throw Failure("Unknown option --\(name) for 'backend shade'.")
            }
        }
        guard !request.input.isEmpty else { throw Failure("Missing --input.") }
        guard request.width > 0 else { throw Failure("Missing --size.") }
        return request
    }

    // MARK: Rendering

    public struct Report {
        public var json: [String: Any]
        public var errors: [String]
        public var passesCompiled: Int
        public var firstFrameMilliseconds: Double
        public var millisecondsAll: [Double]
    }

    static func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

    /// Resolves each shader argument to a file. A bundled or user-folder id goes through
    /// `MPVShaderLibrary.resolve`; an absolute path to a `.glsl` file is used as given and still has to
    /// pass the backend's own validation when it is set.
    public static func resolveShaders(_ arguments: [String]) throws -> [URL] {
        try arguments.map { argument in
            if argument.contains("/") {
                guard argument.hasPrefix("/"), argument.lowercased().hasSuffix(".glsl") else {
                    throw Failure("Shader path must be absolute and end in .glsl: \(argument)")
                }
                var directory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: argument, isDirectory: &directory), !directory.boolValue else {
                    throw Failure("Shader file does not exist: \(argument)")
                }
                return URL(fileURLWithPath: argument)
            }
            do { return try MPVShaderLibrary.resolve(argument) }
            catch let error as FlayerError { throw Failure("Shader '\(argument)' cannot be used: \(error.message)") }
        }
    }

    /// Renders the request and returns the JSON object. Compile errors are reported in the object
    /// (and in `errors`); the caller decides the exit status.
    public static func render(_ request: Request) async throws -> Report {
        let shaderFiles = try resolveShaders(request.shaders)
        let inputURL = URL(fileURLWithPath: request.input)
        guard FileManager.default.isReadableFile(atPath: inputURL.path) else { throw Failure("Input is not a readable local file: \(request.input)") }
        let backend: MPVBackend
        do { backend = try MPVBackend(configuration: .init(audioEnabled: false, frameWidth: request.width, frameHeight: request.height,
                                                           renderMode: .openGL, hardwareDecoding: request.hwdec == "auto")) }
        catch { throw Failure("libmpv could not be initialized: \(error.localizedDescription)") }
        do {
            let report = try await measure(request, files: shaderFiles, input: inputURL, backend: backend)
            backend.renderer.releaseShadeTarget()
            await backend.close()
            return report
        } catch { backend.renderer.releaseShadeTarget(); await backend.close(); throw error }
    }

    private static func measure(_ request: Request, files: [URL], input: URL, backend: MPVBackend) async throws -> Report {
        let renderer = backend.renderer
        let width = request.width, height = request.height
        var effective: [Option] = deterministicDefaults.filter { fallback in !request.options.contains { $0.key == fallback.key } }
            .map { Option(key: $0.key, value: $0.value) }
        effective += request.options
        for option in effective { try await backend.setProperty(option.key, string: option.value) }
        // A still image would otherwise end after the default display time.
        try await backend.setProperty("image-display-duration", string: "inf")
        _ = try await backend.load(url: input, autoplay: false)
        try await backend.waitUntilReady(timeout: 20)

        let isImage = (try? await backend.propertyFlag("current-tracks/video/image")) ?? false
        let frameCount = (try? await backend.propertyDouble("estimated-frame-count")) ?? 0
        let still = isImage || (frameCount > 0 && frameCount <= 1)
        if request.seek > 0 {
            guard !still else { throw Failure("--seek cannot be used with a still image.") }
            do { try await backend.seek(to: request.seek) }
            catch { throw Failure("Seek to \(request.seek)s failed: \(error.localizedDescription)") }
            // The seek command returns when queued; wait until playback has restarted at the target.
            let deadline = Date().addingTimeInterval(10)
            while Date() < deadline {
                let seeking = (try? await backend.propertyFlag("seeking")) ?? false
                let position = (try? await backend.propertyDouble("time-pos")) ?? -1
                if !seeking, position >= request.seek - 0.001, position <= request.seek + 1 { break }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
        }
        try await waitForPendingFrame(renderer)

        // Shaders are set only now, so the first render compiles the whole chain.
        let marker = "Flayer shade probe"
        try await backend.startShaderDiagnostics(expectedPass: marker)
        do { try await backend.setStringListProperty("glsl-shaders", values: files.map(\.path)) }
        catch let error as MPVBackendError { throw Failure("Shader chain rejected: \(error.localizedDescription)") }

        // One persistent target: no texture or framebuffer is allocated inside the timed section.
        try renderer.prepareShadeTarget(width: width, height: height)
        let firstStart = now()
        try renderer.renderToShadeTarget()
        let firstFrame = Double(now() - firstStart) / 1e6

        var samples: [Double] = []
        var stopReason: String?
        var frameNumbers: [Int] = []
        var lastNumber = (try? await backend.propertyDouble("estimated-frame-number")).map { Int($0) } ?? -1
        for _ in 0..<request.frames {
            if !still {
                do {
                    try await backend.stepFrame()
                    // mpv can report the frame that was just rendered as pending again; only a changed
                    // frame number counts as a new frame.
                    let deadline = Date().addingTimeInterval(3)
                    while true {
                        let number = (try? await backend.propertyDouble("estimated-frame-number")).map { Int($0) } ?? lastNumber
                        if number != lastNumber, renderer.needsFrame() { lastNumber = number; break }
                        guard Date() < deadline else { throw Failure("no new frame after frame-step") }
                        try await Task.sleep(nanoseconds: 1_000_000)
                    }
                } catch { stopReason = "\(error.localizedDescription)"; break }    // end of the stream: report the frames that were rendered
            }
            let start = now()
            try renderer.renderToShadeTarget()
            samples.append(Double(now() - start) / 1e6)
            frameNumbers.append(lastNumber)
        }

        var sourceWidth = 0, sourceHeight = 0
        if let w = try? await backend.propertyDouble("video-params/w"), let h = try? await backend.propertyDouble("video-params/h") {
            sourceWidth = Int(w); sourceHeight = Int(h)
        }
        let hwdecCurrent = (try? await backend.propertyString("hwdec-current")) ?? ""
        let diagnostics = await backend.shaderDiagnostics()
        var errors: [String] = []
        if diagnostics.errors > 0 {
            errors.append("\(diagnostics.errors) GPU shader compile or render errors (mpv's log text is not retained by design)")
        }
        // A failed compile leaves a plausible but wrong picture: write nothing.
        var written: String?
        if let path = request.out, errors.isEmpty {
            let frame = try renderer.readShadeTarget(width: width, height: height)
            try frame.writePNG(to: URL(fileURLWithPath: path))
            written = path
        }

        let sorted = samples.sorted()
        func percentile(_ p: Double) -> Any {
            guard !sorted.isEmpty else { return NSNull() }
            let rank = p * Double(sorted.count - 1), low = Int(rank.rounded(.down)), high = Int(rank.rounded(.up))
            return sorted[low] + (sorted[high] - sorted[low]) * (rank - Double(low))
        }
        let object: [String: Any] = [
            "input": request.input,
            "size": ["width": width, "height": height],
            "shaders": files.map(\.lastPathComponent),
            "options": Dictionary(uniqueKeysWithValues: effective.map { ($0.key, $0.value) }),
            "sourceWidth": sourceWidth, "sourceHeight": sourceHeight,
            "stillImage": still,
            "passesCompiled": Int(diagnostics.compiledShaders),
            "shaderErrors": errors,
            "frames": samples.count,
            "firstFrameMilliseconds": firstFrame,
            "renderMillisecondsMedian": percentile(0.5),
            "renderMillisecondsMean": samples.isEmpty ? NSNull() : (samples.reduce(0, +) / Double(samples.count)) as Any,
            "hwdecRequested": request.hwdec,
            "hwdecCurrent": hwdecCurrent.isEmpty ? "no" : hwdecCurrent,
            "persistentTarget": true,
            "renderMillisecondsP95": percentile(0.95),
            "renderMillisecondsAll": samples,
            "timingIncludesReadback": false,
            "frameNumbers": frameNumbers,
            "stoppedEarly": stopReason as Any? ?? NSNull(),
            "out": written as Any? ?? NSNull(),
        ]
        return Report(json: object, errors: errors, passesCompiled: Int(diagnostics.compiledShaders), firstFrameMilliseconds: firstFrame,
                      millisecondsAll: samples)
    }

    /// `needsFrame` also lets mpv's render context pick up the next frame.
    private static func waitForPendingFrame(_ renderer: MPVRenderer, timeout: TimeInterval = 3) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !renderer.needsFrame() {
            guard Date() < deadline else { throw Failure("mpv produced no video frame.") }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    public static let help = """
    backend shade renders frames of a local file through mpv GLSL shaders offscreen (no window) and prints one JSON object:
      Flayer backend shade --input /path/clip.mp4 --size 1920x1080 --shader ravuLiteR3 --shader /abs/path/custom.glsl \\
          --option scale=ewa_lanczossharp --option scale-antiring=0.6 --seek 1.5 --frames 60 --out /path/new-frame.png
    --shader is repeatable and ordered: a bundled shader id or an absolute path to a .glsl file.
    --option is repeatable: scale, cscale, dscale, *-antiring, deband*, dither, dither-depth, sigmoid-upscaling,
    correct-downscaling, linear-downscaling, tone-mapping only. dither=no and icc-profile-auto=no are the defaults.
    --hwdec no|auto (default no): auto uses the player's VideoToolbox decode path; the value mpv actually used is hwdecCurrent in the JSON.
    Timing renders into one persistent offscreen target (no per-frame allocation); --out is not written when compilation failed.
    The first rendered frame (shader compilation included) is reported as firstFrameMilliseconds; --frames more frames
    are timed (video: a new frame each; still image: the same frame re-rendered, "stillImage": true).
    Exit status is non-zero when a shader does not resolve, validate or compile; the reason is on stderr.
    """
}
