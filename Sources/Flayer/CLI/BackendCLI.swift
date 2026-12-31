import Foundation
import AppKit
import CryptoKit
#if canImport(Translation)
import Translation
#endif

/// Headless entry points for reproducible backend verification and frontend handoff.
/// This never constructs AppState or touches the user's player settings/history.
@MainActor
public enum BackendCLI {
    public nonisolated static func handles(_ args: [String]) -> Bool { args.first == "backend" }
    public nonisolated static func needsWindow(_ args: [String]) -> Bool { args.count > 1 && args[1] == "play" }

    public static func run(_ args: [String]) async -> Int32 {
        do {
            guard args.count >= 2 else { print(help); return 2 }
            let command = args[1]
            if command == "shade" {
                let report = try await ShadeCommand.render(try ShadeCommand.parse(Array(args.dropFirst(2))))
                try emit(report.json)
                if !report.errors.isEmpty { throw CLIError.message("Shader chain failed to compile: " + report.errors.joined(separator: "; ")) }
                return 0
            }
            if command == "poster" {
                try emit(try await PosterCommand.run(try PosterCommand.parse(Array(args.dropFirst(2)))))
                return 0
            }
            if command == "cinema" {
                let (output, exitCode) = try await CinemaCommand.execute(Array(args.dropFirst(2)))
                try emit(output)
                return exitCode
            }
            let options = try parse(Array(args.dropFirst(2)))
            switch command {
            case "help", "--help", "-h": print(help)
            case "capabilities": try await capabilities()
            case "resolve":
                var input = try required("input", options)
                try refuseHandoffInput(input)
                // A shared sentence gives its web address.
                switch LinkExtractor.target(of: input) {
                case .address(let url): input = url.absoluteString
                case .refused(let error): throw error
                case .other: break
                }
                let policy = LiveQualityPolicy(maximumHeight: options["max-height"].flatMap(Int.init),
                    allowedTransports: [.hls, .http, .flv, .dash])
                if let url = URL(string: input), NativeLiveResolver.shouldResolveWebpage(url) {
                    let resolution = try await NativeLiveResolver().resolve(url: url, policy: options["max-height"].flatMap(Int.init).map { .maximumHeight($0) } ?? .best)
                    try emit(["provider": "native", "platform": resolution.room.platform.id,
                        "title": resolution.room.title, "warnings": resolution.warnings,
                        "isLive": resolution.room.isLive as Any? ?? NSNull(), "liveStatus": resolution.room.status.rawValue,
                        "selected": nativeCandidateJSON(resolution.selected),
                        "candidates": resolution.candidates.map(nativeCandidateJSON)])
                    return 0
                }
                let result = try await LiveResolver().resolve(input: input, policy: policy)
                try emit([
                    "provider": result.provider.rawValue, "platform": result.platform?.rawValue as Any? ?? NSNull(),
                    "title": result.title, "isLive": result.isLive as Any? ?? NSNull(), "warnings": result.warnings,
                    "selected": variantJSON(result.selected), "variants": result.variants.map(variantJSON)
                ])
            case "subtitle-sync", "episode-patterns": try emit(try await LocalSignalCommand.run(command, options))
            case "inspect": try await inspect(options)
            case "play": try await playWindow(options)
            case "translate": try await translate(options)
            default: throw CLIError.message("Unknown backend command. Use 'backend help'.")
            }
            return 0
        } catch {
            let message = (error as? FlayerError).map { [$0.message, $0.detail].compactMap { $0 }.joined(separator: " — ") } ?? error.localizedDescription
            let object: [String: Any] = ["ok": false, "error": message, "category": (error as? FlayerError)?.category.rawValue ?? "other"]
            if let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
               let value = String(data: data, encoding: .utf8) { FileHandle.standardError.write(Data((value + "\n").utf8)) }
            return error is CancellationError ? 130 : 1
        }
    }

    private static func capabilities() async throws {
        let tools = LiveToolCapabilities.discover()
        var versions: [String: String] = [:]
        for (name, path) in [("streamlink", tools.streamlink), ("yt-dlp", tools.ytDLP),
                              ("ffmpeg", BackendToolLocator.executable("ffmpeg"))] {
            if let path, FileManager.default.isExecutableFile(atPath: path.path) {
                let result = try await BackendProcess.run(executable: path, arguments: name == "ffmpeg" ? ["-version"] : ["--version"], timeout: 45)
                versions[name] = String(decoding: result.stdout, as: UTF8.self).split(separator: "\n").first.map(String.init) ?? ""
            }
        }
        var mpv: [String: Any] = ["available": false]
        do {
            let backend = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL, hardwareDecoding: true))
            mpv = ["available": true, "library": backend.libraryPath,
                   "surface": "OpenGL CAOpenGLLayer", "gpuPresentation": true, "floatFramebuffer": backend.renderer.isFloatFramebuffer,
                   "hdrPresentation": "HDR/Dolby Vision MP4/MOV decodable in hardware: AVFoundation (EDR on EDR screens, system tone mapping otherwise); other HDR: mpv tone-mapped to 8-bit SDR; mpv EDR output is an experimental float-framebuffer option"]
            await backend.close()
        } catch { mpv["reason"] = "libmpv could not be initialized" }
        let catalog = try CommandCatalog()
        let shaderRoot = try MPVShaderLibrary.resolve(MPVShaderLibrary.probeIdentifier)
        try emit(["schemaVersion": 1, "nativeBackend": mpv, "tools": versions,
                  "resources": ["commandCatalogCount": catalog.entries.count, "shaderProbePresent": FileManager.default.fileExists(atPath: shaderRoot.path)],
                  "nativeLiveSites": ["bilibili", "douyu", "huya", "douyin"],
                  "optionalWebResolverAvailable": tools.canResolveWebpages,
                  "dependencies": BackendToolLocator.status().map { ["name": $0.name, "available": $0.available, "installationHint": $0.installationHint] as [String: Any] },
                  "translation": ["formats": ["srt", "vtt", "ass", "ssa"], "engines": ["apple", "deeplx"],
                                  "appleBackgroundRequires": "macOS 26+ and installed language models",
                                  "secrets": "Keychain; no tokens in arguments or settings"]])
    }

    private static func inspect(_ options: [String: String]) async throws {
        let input = try required("input", options)
        let width = options["width"].flatMap(Int.init) ?? 960
        let height = options["height"].flatMap(Int.init) ?? 540
        let session = try FlayerPlaybackSession(configuration: .init(audioEnabled: options["audio"] == "yes",
                                                                      frameWidth: width, frameHeight: height))
        do {
            try await session.open(input, autoplay: false)
            if let subtitle = options["subtitle"] {
                try await session.engine.loadSubtitle(url: URL(fileURLWithPath: subtitle))
            }
            if let seconds = options["at"].flatMap(Double.init) { try await session.seek(to: seconds) }
            // Service the actual renderer; no synthetic image is produced.
            var frame: MPVSoftwareFrame?
            for _ in 0..<100 {
                frame = try await session.frame()
                if frame != nil { break }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            if let path = options["frame"] {
                let url = URL(fileURLWithPath: path)
                guard !FileManager.default.fileExists(atPath: url.path) else { throw CLIError.message("Frame output already exists; choose a new filename.") }
                guard let frame else { throw CLIError.message("No decoded video frame was produced.") }
                try frame.writePNG(to: url)
            }
            let snapshot = await session.snapshot()
            let p = snapshot.playback
            let exported = try await exportSubtitle(options, input: input, tracks: p.tracks)
            try emit(["state": p.state.rawValue, "title": snapshot.title,
                      "duration": p.duration, "position": p.position, "seekable": p.seekable,
                      "video": ["width": p.width, "height": p.height],
                      "tracks": p.tracks.map { ["id": $0.id, "kind": $0.kind, "codec": $0.codec,
                                                 "language": $0.language, "external": $0.external, "ffIndex": $0.ffIndex as Any? ?? NSNull()] as [String: Any] },
                      "chapters": p.chapters.map { ["id": $0.id, "title": $0.title, "time": $0.time] as [String: Any] },
                      "renderer": p.renderer, "renderedFrame": frame != nil, "subtitleExport": exported as Any? ?? NSNull(),
                      "quality": snapshot.quality as Any? ?? NSNull(), "warnings": snapshot.warnings])
            await session.close()
        } catch { await session.close(); throw error }
    }

    private static func exportSubtitle(_ options: [String: String], input: String, tracks: [MPVTrack]) async throws -> [String: Any]? {
        guard options["subtitle-output"] != nil || options["export-subtitle-id"] != nil else { return nil }
        let output = URL(fileURLWithPath: try required("subtitle-output", options))
        guard let id = Int(try required("export-subtitle-id", options)),
              let track = tracks.first(where: { $0.kind == "sub" && $0.id == id && !$0.external }), let index = track.ffIndex else {
            throw CLIError.message("Choose an existing embedded text subtitle ID from inspect tracks.")
        }
        let format = ["ass","ssa"].contains(track.codec.lowercased()) ? "ass" : "srt"
        guard output.pathExtension.lowercased() == format else { throw CLIError.message("Subtitle output must use ." + format) }
        let source = input.hasPrefix("file://") ? URL(string: input) : URL(fileURLWithPath: input)
        guard let source, source.isFileURL, FileManager.default.fileExists(atPath: source.path), source != output else {
            throw CLIError.message("Embedded subtitle export requires a local media file and a new output filename.")
        }
        let directory = output.deletingLastPathComponent().appendingPathComponent(".Flayer-export-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let exporter = try EmbeddedSubtitleExporter(temporaryDirectory: directory)
        let temporary = try await exporter.export(mediaURL: source, streamIndex: index, codec: track.codec)
        try BackendFilePublication.moveExclusively(temporary, to: output)
        return ["saved":true, "format":format, "streamIndex":index]
    }

    static func translate(_ options: [String: String], deepLXCredentials: any TranslationCredentialStoring = TranslationCredentialStore()) async throws {
        let source = URL(fileURLWithPath: try required("input", options))
        let output = URL(fileURLWithPath: try required("output", options))
        let from = options["source"] ?? "auto", to = try required("target", options)
        let mode = SubtitleTranslationMode(rawValue: options["mode"] ?? "bilingual")
        guard let mode else { throw CLIError.message("Mode must be bilingual or translatedOnly.") }
        let translator: any SubtitleTextTranslating
        switch options["engine"] ?? "apple" {
        case "deeplx":
            guard let url = DeepLXConfiguration.validatedEndpoint(try required("endpoint", options)) else { throw SubtitleTranslationError.invalidEndpoint }
            translator = try DeepLXSubtitleTranslator(configuration: .init(endpoint: url, tokenAccount: options["token-account"]), credentials: deepLXCredentials)
        case "apple":
            #if canImport(Translation)
            if #available(macOS 26.0, *) {
                translator = try AppleSubtitleTranslator(installedSource: from, targetLanguage: to)
            } else { throw SubtitleTranslationError.appleUnavailable }
            #else
            throw SubtitleTranslationError.appleUnavailable
            #endif
        default: throw CLIError.message("Engine must be apple or deeplx.")
        }
        let result = try await SubtitleTranslationService.translateFile(source: source, destination: output,
            sourceLanguage: from, targetLanguage: to, mode: mode, using: translator)
        try emit(["ok": true, "output": output.path, "segments": result.translatedSegmentCount,
                  "skippedCues": result.skippedCueCount, "warnings": result.warnings])
    }

    private static func nativeCandidateJSON(_ candidate: LiveStreamCandidate) -> [String: Any] {
        ["id": candidate.id, "label": candidate.label, "url": LiveRedaction.url(candidate.url),
         "hasRequestHeaders": !candidate.headers.isEmpty, "lineID": candidate.lineID,
         "height": candidate.height as Any? ?? NSNull(), "codec": candidate.codec as Any? ?? NSNull()]
    }
    private static func variantJSON(_ variant: LiveVariant) -> [String: Any] {
        ["id": variant.id, "label": variant.label, "transport": variant.transport.rawValue,
         "height": variant.height, "fps": variant.framesPerSecond, "url": LiveRedaction.url(variant.url),
         "hasRequestHeaders": !variant.headers.isEmpty]
    }
    private static func emit(_ object: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        FileHandle.standardOutput.write(data); FileHandle.standardOutput.write(Data("\n".utf8))
    }
    /// Magnet links and .torrent files are handed to another application by the app; this tool plays media only.
    private static func refuseHandoffInput(_ input: String) throws {
        let request = FlayerOpenRequest(source: .text(input))
        guard HandoffRecogniser.split(request: request, cloudAvailable: { false }).remaining != nil else {
            throw CLIError.message("Magnet links and .torrent files are not media; this tool does not open them.")
        }
    }
    private static func required(_ key: String, _ options: [String: String]) throws -> String {
        guard let value = options[key], !value.isEmpty else { throw CLIError.message("Missing --\(key).") }; return value
    }
    private static func parse(_ args: [String]) throws -> [String: String] {
        var result: [String: String] = [:], index = 0
        while index < args.count {
            guard args[index].hasPrefix("--"), index + 1 < args.count else { throw CLIError.message("Options must use --name value pairs.") }
            let key = String(args[index].dropFirst(2))
            guard result[key] == nil else { throw CLIError.message("Duplicate option --\(key).") }
            result[key] = args[index + 1]; index += 2
        }
        return result
    }
    private enum CLIError: LocalizedError {
        case message(String)
        var errorDescription: String? { if case .message(let message) = self { return message }; return nil }
    }
    public static let help = """
    Flayer backend tools (no player UI or history is opened):
      Flayer backend capabilities
      Flayer backend subtitle-sync --input /path/episode.mkv --subtitle /path/source.srt [--audio-ordinal 0] [--confirm PREVIEW_ID --out /path/new.srt]
      Flayer backend episode-patterns --series SERIES --edition CUT --episode-1 /path/1.mkv --episode-2 /path/2.mkv --episode-3 /path/3.mkv [--episode-4 /path/4.mkv ...] [--audio-ordinal 0]
      Flayer backend play --input /path/movie.mkv --seconds 30 --engine mpv --stats-output /path/stats.json
      Flayer backend resolve --input https://live.bilibili.com/ROOM
      Flayer backend inspect --input /path/movie.mkv --subtitle /path/movie.ass --at 1 --frame /path/new-frame.png
      Flayer backend inspect --input /path/movie.mkv --export-subtitle-id 1 --subtitle-output /path/new.ass
      Flayer backend shade --input /path/clip.mp4 --size 1920x1080 --shader ravuLiteR3 --option scale=ewa_lanczossharp --frames 60 --out /path/new.png
      Flayer backend translate --input /path/movie.ass --output /path/new-bilingual.ass --source en --target zh-Hans --engine apple
      Flayer backend translate --input /path/movie.srt --output /path/new.srt --target ja --engine deeplx --endpoint http://127.0.0.1:1188/translate --mode bilingual
      Flayer backend poster --input /path/movie.mkv [--offline] --out /path/new-poster.png
      Flayer backend cinema <sources|add-folder|remove-source|scan|shelves|exclude|restore|summary> --db /path/cinema.sqlite [...]
    backend poster: names the source that made the poster (side-car, embedded, generated), the parsed title, year, season, episode, kind and series key, and timings, as JSON. It opens no library. Without --offline it asks Bangumi, TVmaze and (when a key exists) TMDB for a poster and reports which service answered and how many requests went out; with --offline it makes no request.
    backend shade: repeatable --shader (bundled id or absolute .glsl) and --option (allowlisted mpv scaler/deband/dither options),
    --seek, --hwdec no|auto, --frames N timed frames after the compile frame; JSON on stdout, non-zero exit if a shader fails. See ShadeCommand.help.
    DeepLX reads its optional token only from Keychain. Omit --token-account or use the endpoint origin account 'flayer.deeplx.<scheme>://<host>[:port]'.
    Resolved stream URLs/headers are redacted in CLI output; the Swift API returns them in memory.
    """
}

extension BackendCLI {
    private static func playWindow(_ options: [String: String]) async throws {
        if options["memory-acceptance"] == "yes" { try await playMemoryAcceptance(options); return }
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Flayer visible playback verification")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        let input = try required("input", options)
        let requestedSeconds = options["seconds"].flatMap(Double.init) ?? 30
        guard requestedSeconds.isFinite, (1...3600).contains(requestedSeconds) else {
            throw CLIError.message("--seconds must be between 1 and 3600.")
        }
        let preference = options["engine"].flatMap(FlayerEngineKind.init(rawValue:))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-Validation-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let controller = PlaybackCoordinator(configuration: .init(audioEnabled: options["audio"] != "no", persistHistory: false),
            playlist: PlaylistStore(fileURL: directory.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: directory.appendingPathComponent("library.sqlite")))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 720),
                              styleMask: [.titled,.closable,.miniaturizable,.resizable], backing: .buffered, defer: false)
        let lifetime = BackendValidationWindowLifetime()
        window.delegate = lifetime; window.isReleasedWhenClosed = false
        window.title = FL("Flayer 后端验证"); window.contentView = controller.videoView
        if options["always-on-top"] == "yes" { window.level = .floating; window.hidesOnDeactivate = false }
        window.center(); window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
        do {
            let previousRenderedFrames = controller.mpv?.renderer.metrics().renderedFrames ?? 0
            let openStarted = ProcessInfo.processInfo.systemUptime
            try refuseHandoffInput(input)
            try await controller.open(.init(source: .text(input), enginePreference: preference))
            let openElapsed = ProcessInfo.processInfo.systemUptime - openStarted
            let readyRenderedFrames = max(previousRenderedFrames, controller.mpv?.renderer.metrics().renderedFrames ?? 0)
            let firstRenderedFrameElapsed = try await firstRenderedFrame(controller, since: openStarted, after: readyRenderedFrames)
            if let subtitleID = options["subtitle-id"].flatMap(Int.init), let core = controller.mpv { try await core.selectTrack(kind: "sub", id: subtitleID) }
            if options["pip"] == "yes" { try await controller.startPictureInPicture() }
            if options["loop"] == "yes", let core = controller.mpv { try await core.setProperty("loop-file", string: "inf") }
            let started = ProcessInfo.processInfo.systemUptime
            var samples: [[String: Any]] = []
            var savedFrame = false
            let frameAt = options["frame-at"].flatMap(Double.init)
            while !lifetime.closed && ProcessInfo.processInfo.systemUptime - started < requestedSeconds {
                try await Task.sleep(nanoseconds: 1_000_000_000)
                let stats = controller.model.stats
                let renderMetrics = controller.mpv?.renderer.metrics()
                if !savedFrame, let frameAt, ProcessInfo.processInfo.systemUptime - started >= frameAt, let output = options["frame"], let core = controller.mpv {
                    let target = URL(fileURLWithPath: output)
                    guard !FileManager.default.fileExists(atPath: target.path) else { throw CLIError.message("Frame destination exists.") }
                    try core.renderer.readFrame(width: 1280, height: 720).writePNG(to: target)
                    savedFrame = true
                }
                samples.append(["elapsed": ProcessInfo.processInfo.systemUptime - started,
                    "position": controller.model.position, "hardwareDecoding": controller.model.media?.hardwareDecoding ?? false,
                    "renderer": controller.model.media?.renderer ?? "", "droppedFrames": stats?.droppedFrames ?? 0,
                    "decoderDroppedFrames": stats?.decoderDroppedFrames ?? 0, "displayFPS": stats?.displayFPS as Any? ?? NSNull(),
                    "windowVisible": window.isVisible, "windowOccluded": !window.occlusionState.contains(.visible), "applicationActive": NSApp.isActive,
                    "renderedFrames": renderMetrics?.renderedFrames ?? 0,
                    "intentionallySkippedFrames": renderMetrics?.intentionallySkippedFrames ?? 0,
                    "applicationOcclusionRaw": NSApp.occlusionState.rawValue,
                    "layerWidth": renderMetrics?.frameWidth ?? 0, "layerHeight": renderMetrics?.frameHeight ?? 0,
                    "selectedSubtitle": controller.model.selectedTracks[.subtitle]?.raw as Any? ?? NSNull(),
                    "pictureInPictureActive": controller.isPictureInPictureActive])
            }
            let object: [String: Any] = ["elapsed": ProcessInfo.processInfo.systemUptime - started,
                "openElapsed": openElapsed, "firstRenderedFrameElapsed": firstRenderedFrameElapsed as Any? ?? NSNull(),
                "openPhases": controller.lastOpenPhaseSeconds, "engine": controller.model.engine.rawValue, "samples": samples,
                "hardwareDecoding": controller.model.media?.hardwareDecoding ?? false,
                "renderer": controller.model.media?.renderer ?? ""]
            if let output = options["stats-output"] {
                let url = URL(fileURLWithPath: output)
                guard !FileManager.default.fileExists(atPath: url.path) else { throw CLIError.message("Stats output already exists.") }
                try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted,.sortedKeys]).write(to: url, options: .withoutOverwriting)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            }
            if !savedFrame, let output = options["frame"] {
                let target = URL(fileURLWithPath: output)
                guard !FileManager.default.fileExists(atPath: target.path), let core = controller.mpv else { throw CLIError.message("Frame destination exists or mpv is inactive.") }
                let frame = try core.renderer.readFrame(width: 1280, height: 720)
                try frame.writePNG(to: target)
            }
            try emit(object)
            window.delegate = nil; window.close(); await controller.shutdown()
        } catch { window.delegate = nil; window.close(); await controller.shutdown(); throw error }
    }

    /// A renderer increment and ready native generation are both required. This
    /// measures the observed first rendered frame, not merely load completion.
    private static func firstRenderedFrame(_ controller: PlaybackCoordinator, since started: TimeInterval,
                                           after previous: Int64) async throws -> Double? {
        guard let core = controller.mpv else { return nil }
        let native = await core.playbackSnapshot(), generation = controller.generation
        guard native.width > 0, native.height > 0 else { return nil }
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while ProcessInfo.processInfo.systemUptime < deadline {
            try Task.checkCancellation()
            let state = await core.playbackSnapshot(), metrics = core.renderer.metrics()
            guard controller.generation == generation, state.generation == native.generation else { throw MPVBackendError.superseded }
            let opening: Bool
            if case .opening = controller.model.phase { opening = true } else { opening = false }
            if (state.state == .playing || state.state == .paused), !opening,
               metrics.renderedFrames > previous, metrics.frameWidth > 0, metrics.frameHeight > 0 {
                return ProcessInfo.processInfo.systemUptime - started
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        return nil
    }

    /// Explicit diagnostic only. The ordinary play branch above is unchanged
    /// apart from its additional first-render observation.
    private static func playMemoryAcceptance(_ options: [String: String]) async throws {
        let seconds = options["seconds"].flatMap(Double.init) ?? 1800
        let closeSeconds = options["close-observe-seconds"].flatMap(Double.init) ?? 60
        guard seconds.isFinite, seconds >= 1800, seconds <= 3600,
              closeSeconds.isFinite, closeSeconds >= 60, closeSeconds <= 300 else {
            throw CLIError.message("Memory acceptance requires at least1800 playback seconds and60 close-observation seconds.")
        }
        func local(_ value: String) throws -> URL {
            guard value.hasPrefix("/"), FileManager.default.fileExists(atPath:value) else {
                throw CLIError.message("Memory acceptance requires existing absolute local generated-media paths.")
            }
            return URL(fileURLWithPath:value).standardizedFileURL
        }
        let initial = try local(required("input",options)), alternate = try local(required("switch-input",options))
        guard initial != alternate else { throw CLIError.message("Memory acceptance requires two different generated files.") }
        let destination = URL(fileURLWithPath:try required("stats-output",options))
        let progressURL = URL(fileURLWithPath:try required("acceptance-progress-output",options))
        guard destination.path.hasPrefix("/"), progressURL.path.hasPrefix("/"), destination != progressURL,
              !FileManager.default.fileExists(atPath:destination.path), !FileManager.default.fileExists(atPath:progressURL.path) else {
            throw CLIError.message("Acceptance evidence paths must be new absolute files.")
        }
        try Data().write(to:progressURL,options:.withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:progressURL.path)
        let progress = try FileHandle(forWritingTo:progressURL)
        defer { try? progress.close() }
        func event(_ object: [String:Any]) throws {
            var data = try JSONSerialization.data(withJSONObject:object,options:[.sortedKeys]);data.append(10)
            try progress.write(contentsOf:data); try progress.synchronize()
        }
        let binary = Bundle.main.executableURL ?? URL(fileURLWithPath:CommandLine.arguments[0])
        let revision = options["source-revision"] ?? "unspecified"
        guard revision == "unspecified" || revision.range(of:"^[0-9a-f]{7,40}(?:-dirty)?$",options:.regularExpression) != nil else {
            throw CLIError.message("Source revision must be a commit hash with optional -dirty suffix.")
        }
        func hash(_ url: URL) throws -> String {
            let file = try FileHandle(forReadingFrom:url); defer { try? file.close() }
            var digest = SHA256()
            while let block = try file.read(upToCount:1024 * 1024), !block.isEmpty { digest.update(data:block) }
            return digest.finalize().map { String(format:"%02x",$0) }.joined()
        }
        let identity: [String:Any] = ["binarySHA256":try hash(binary),"initialMediaSHA256":try hash(initial),
            "alternateMediaSHA256":try hash(alternate),"sourceRevisionProvided":revision]
        let activity = ProcessInfo.processInfo.beginActivity(options:[.userInitiated,.latencyCritical,.idleSystemSleepDisabled,.idleDisplaySleepDisabled],reason:"Flayer explicit thirty-minute acceptance")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-MemoryAcceptance-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        defer { try? FileManager.default.removeItem(at:directory) }
        let suite = "flayer.memory.acceptance."+UUID().uuidString
        guard let defaults = UserDefaults(suiteName:suite) else { throw CLIError.message("Could not create isolated acceptance defaults.") }
        defer { FlayerIsolatedDefaults.removeDomain(suite, defaults: defaults) }
        var prefs = FlayerSystemCommandService.Preferences();prefs.preventScreensaver = false;prefs.similarFiles = .selected
        defaults.set(try JSONEncoder().encode(prefs),forKey:FlayerSystemCommandService.defaultsKey)
        let library = MediaLibrary(databaseURL:directory.appendingPathComponent("01 library.sqlite"))
        defer { library.close() }
        let controller = PlaybackCoordinator(configuration:.init(audioEnabled:false,persistHistory:false),
            playlist:PlaylistStore(fileURL:directory.appendingPathComponent("02 playlist.json"),defaults:defaults),library:library,commandDefaults:defaults)
        let window = NSWindow(contentRect:.init(x:0,y:0,width:1280,height:720),styleMask:[.titled,.closable,.resizable],backing:.buffered,defer:false)
        let lifetime = BackendValidationWindowLifetime();window.delegate = lifetime;window.isReleasedWhenClosed = false
        window.title = FL("Flayer 三十分钟诊断");window.contentView = controller.videoView
        if options["always-on-top"] == "yes" { window.level = .floating;window.hidesOnDeactivate = false }
        window.center();window.makeKeyAndOrderFront(nil);NSApp.activate(ignoringOtherApps:true)
        var samples: [[String:Any]] = [], switches: [[String:Any]] = []
        var stableStart: MPVPlaybackSnapshot?, stableEnd: MPVPlaybackSnapshot?
        var started = ProcessInfo.processInfo.systemUptime
        var report: [String:Any] = ["diagnostic":"memoryAcceptance","identity":identity,"requiredPlaybackSeconds":seconds,
            "requiredStable4KSeconds":600,"requiredSwitchCount":20,"rssMeasurement":"External ps every60sec; steady60sec baseline; <=100MB growth and post-close decrease evaluated externally",
            "pid":ProcessInfo.processInfo.processIdentifier,"sampleIntervalSeconds":5,"noAudioOutput":true]
        do {
            let openStarted = ProcessInfo.processInfo.systemUptime
            try await controller.open(.init(source:.url(initial),autoplay:true,enginePreference:.mpv))
            guard let core = controller.mpv else { throw CLIError.message("Memory acceptance requires native mpv.") }
            let openElapsed = ProcessInfo.processInfo.systemUptime-openStarted
            guard let first = try await firstRenderedFrame(controller,since:openStarted,after:0) else { throw CLIError.message("No rendered initial frame within5sec of readiness.") }
            try await core.setProperty("loop-file",string:"inf")
            let initialState = await core.playbackSnapshot()
            let sourceFPS = try await core.propertyDouble("container-fps") ?? 0
            guard initialState.width == 3840, initialState.height == 2160, initialState.duration >= 600,
                  initialState.hardwareDecoder == "videotoolbox", (initialState.bitDepth ?? 0) >= 10,
                  sourceFPS >= 59, sourceFPS <= 61,
                  initialState.videoCodec?.lowercased().contains("hevc") == true else {
                throw CLIError.message("Initial sample must be a ten-minute3840x2160 HEVC10 VideoToolbox stream.")
            }
            started = ProcessInfo.processInfo.systemUptime;stableStart = initialState
            report["openElapsed"] = openElapsed;report["firstRenderedFrameElapsed"] = first
            try event(["event":"playbackStarted","timestampUnix":Date().timeIntervalSince1970,"pid":ProcessInfo.processInfo.processIdentifier,"identity":identity])
            var nextSample = 0.0, nextSwitch = 0, baselineMarked = false
            var previousDrop = initialState.droppedFrames, previousDecoderDrop = initialState.decoderDroppedFrames
            var stableDrops = 0, stableDecoderDrops = 0, stableCounterReset = false
            var resetUnobservedDropUpperBound = 0, previousPosition = initialState.position
            var previousCounterTime = started
            var stableSamplesVisible = true, stableSamplesHardware = true
            let stableRenderedStart = core.renderer.metrics().renderedFrames
            var stableRenderedEnd = stableRenderedStart
            while ProcessInfo.processInfo.systemUptime-started < seconds {
                try Task.checkCancellation()
                guard !lifetime.closed else { throw CLIError.message("Acceptance window closed before1800sec completion.") }
                let elapsed = ProcessInfo.processInfo.systemUptime-started
                if !baselineMarked, elapsed >= 60 {
                    baselineMarked = true
                    try event(["event":"steadyStateRSSBaseline","elapsed":elapsed,"timestampUnix":Date().timeIntervalSince1970])
                }
                if stableEnd == nil {
                    let current = await core.playbackSnapshot()
                    let counterTime = ProcessInfo.processInfo.systemUptime
                    let reset = current.droppedFrames < previousDrop || current.decoderDroppedFrames < previousDecoderDrop || current.position+0.1 < previousPosition
                    stableCounterReset = stableCounterReset || reset
                    if reset {
                        // A loop can reset counters between polls. Count every
                        // possible decoder+display drop in that interval against
                        // acceptance, instead of silently losing pre-reset drops.
                        resetUnobservedDropUpperBound += Int(ceil((counterTime-previousCounterTime)*sourceFPS))*2
                    }
                    stableDrops += current.droppedFrames >= previousDrop ? current.droppedFrames-previousDrop : current.droppedFrames
                    stableDecoderDrops += current.decoderDroppedFrames >= previousDecoderDrop ? current.decoderDroppedFrames-previousDecoderDrop : current.decoderDroppedFrames
                    previousDrop = current.droppedFrames;previousDecoderDrop = current.decoderDroppedFrames
                    previousPosition = current.position;previousCounterTime = counterTime
                    stableSamplesHardware = stableSamplesHardware && current.hardwareDecoder == "videotoolbox"
                    stableSamplesVisible = stableSamplesVisible && window.isVisible && window.occlusionState.contains(.visible)
                    if elapsed >= 600 { stableEnd = current;stableRenderedEnd = core.renderer.metrics().renderedFrames }
                }
                let due = 600 + Double(nextSwitch+1) * (seconds-600)/21
                if nextSwitch < 20, elapsed >= due {
                    let previous = core.renderer.metrics().renderedFrames
                    let switchStarted = ProcessInfo.processInfo.systemUptime
                    try await controller.open(.init(source:.url(nextSwitch.isMultiple(of:2) ? alternate : initial),autoplay:true,enginePreference:.mpv))
                    guard let current = controller.mpv else { throw CLIError.message("Native backend missing after switch.") }
                    let readyBaseline = max(previous,current.renderer.metrics().renderedFrames)
                    guard let frame = try await firstRenderedFrame(controller,since:switchStarted,after:readyBaseline) else { throw CLIError.message("No current-generation frame after switch.") }
                    try await current.setProperty("loop-file",string:"inf")
                    let native = await current.playbackSnapshot()
                    let row: [String:Any] = ["event":"sourceSwitched","index":nextSwitch+1,"plannedElapsed":due,
                        "elapsed":ProcessInfo.processInfo.systemUptime-started,"sourceSlot":nextSwitch.isMultiple(of:2) ? 1:0,
                        "generation":controller.generation,"nativeGeneration":native.generation,"nativeState":native.state.rawValue,
                        "firstRenderedFrameElapsed":frame,"timestampUnix":Date().timeIntervalSince1970]
                    switches.append(row);try event(row);nextSwitch += 1
                }
                if elapsed >= nextSample {
                    let current = await core.playbackSnapshot(), metrics = core.renderer.metrics()
                    guard current.state != .failed, current.state != .closed else { throw CLIError.message("Native playback failed during acceptance.") }
                    let row: [String:Any] = ["event":"sample","elapsed":ProcessInfo.processInfo.systemUptime-started,
                        "timestampUnix":Date().timeIntervalSince1970,"phase":elapsed < 600 ? "stable4K":"switching",
                        "position":current.position,"nativeGeneration":current.generation,"nativeState":current.state.rawValue,
                        "width":current.width,"height":current.height,"hwdec":current.hardwareDecoder,"fps":current.displayFPS as Any? ?? NSNull(),
                        "droppedFrames":current.droppedFrames,"decoderDroppedFrames":current.decoderDroppedFrames,
                        "renderedFrames":metrics.renderedFrames,"intentionallySkippedFrames":metrics.intentionallySkippedFrames,
                        "layerWidth":metrics.frameWidth,"layerHeight":metrics.frameHeight,"windowVisible":window.isVisible,
                        "windowOccluded":!window.occlusionState.contains(.visible),"applicationActive":NSApp.isActive]
                    samples.append(row);try event(row);nextSample += 5
                }
                try await Task.sleep(for:.milliseconds(50))
            }
            guard switches.count == 20, stableStart != nil, stableEnd != nil else { throw CLIError.message("Incomplete stable phase or switch schedule.") }
            let dropped = stableDrops, decoderDropped = stableDecoderDrops
            report["playbackSeconds"] = ProcessInfo.processInfo.systemUptime-started
            report["stable4K"] = ["seconds":600,"droppedFrames":dropped,"decoderDroppedFrames":decoderDropped,
                "sourceFPS":sourceFPS,"dropRatio":Double(dropped+decoderDropped)/(600*sourceFPS),
                "resetUnobservedDropUpperBound":resetUnobservedDropUpperBound,
                "conservativeDropRatio":Double(dropped+decoderDropped+resetUnobservedDropUpperBound)/(600*sourceFPS),
                "dropRatioBelow0_005":Double(dropped+decoderDropped+resetUnobservedDropUpperBound)/(600*sourceFPS) < 0.005,
                "counterResetDetected":stableCounterReset,"allSamplesVisible":stableSamplesVisible,
                "allSamplesVideoToolbox":stableSamplesHardware,"renderedFramesDelta":stableRenderedEnd-stableRenderedStart,
                "validForDropAcceptance":stableSamplesVisible && stableSamplesHardware && stableRenderedEnd > stableRenderedStart]
            try event(["event":"beforeMediaClose","timestampUnix":Date().timeIntervalSince1970,
                "elapsed":ProcessInfo.processInfo.systemUptime-started])
            // Give the external per-process RSS observer a definite pre-close sample.
            try await Task.sleep(for:.seconds(5))
            controller.close()
            let stopDeadline = ProcessInfo.processInfo.systemUptime+5
            while !(await core.playbackSnapshot()).nativeIdle, ProcessInfo.processInfo.systemUptime < stopDeadline { try await Task.sleep(for:.milliseconds(20)) }
            let closed = await core.playbackSnapshot()
            guard closed.nativeIdle, controller.model.media == nil else { throw CLIError.message("Media close did not settle before RSS observation.") }
            try event(["event":"mediaClosed","timestampUnix":Date().timeIntervalSince1970,"elapsed":ProcessInfo.processInfo.systemUptime-started,"nativeIdle":true])
            let closedAt = ProcessInfo.processInfo.systemUptime
            while ProcessInfo.processInfo.systemUptime-closedAt < closeSeconds {
                try Task.checkCancellation();try await Task.sleep(for:.seconds(5))
                try event(["event":"postClose","timestampUnix":Date().timeIntervalSince1970,"closedSeconds":ProcessInfo.processInfo.systemUptime-closedAt,
                    "nativeIdle":(await core.playbackSnapshot()).nativeIdle,"hasMedia":controller.model.media != nil])
            }
            report["status"] = "completedRequiresExternalRSSAssessment";report["closeSettled"] = true
            report["closeObservationSeconds"] = ProcessInfo.processInfo.systemUptime-closedAt
            report["samples"] = samples;report["switches"] = switches
            try JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys]).write(to:destination,options:.withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:destination.path)
            try emit(report)
            window.delegate = nil;window.close();await controller.shutdown()
        } catch {
            report["status"] = "failed";report["elapsed"] = ProcessInfo.processInfo.systemUptime-started
            report["samples"] = samples;report["switches"] = switches
            try? event(["event":"failed","timestampUnix":Date().timeIntervalSince1970,"elapsed":ProcessInfo.processInfo.systemUptime-started])
            if !FileManager.default.fileExists(atPath:destination.path) {
                try? JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys]).write(to:destination,options:.withoutOverwriting)
                try? FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:destination.path)
            }
            window.delegate = nil;window.close();await controller.shutdown();throw error
        }
    }
}

@MainActor private final class BackendValidationWindowLifetime: NSObject, NSWindowDelegate {
    var closed = false
    func windowWillClose(_ notification: Notification) { closed = true }
}
