import Foundation
import Observation

@Observable @MainActor
public final class FlayerVideoPreferenceChanges {
    public internal(set) var count = 0
}

/// State and native application for classic 视频 / 帧位 / 比例 / 特效 commands.
/// Persistent choices (3D output, filters, margins, shader stacks…) survive restarts;
/// per-file conditions (3D from file name, resize thresholds, filter
/// gates) are re-evaluated by `mediaDidOpen()`. Filters go into labelled slots that the
/// coordinator composes with its own `vf`, so no feature wipes another.
@MainActor
public final class FlayerVideoCommandService {
    public enum StereoMode: String, Codable, Sendable { case off, always, auto }
    public enum StereoInput: String, Codable, Sendable { case sbs, tab, flat }
    public enum ImageGate: String, Codable, Sendable { case always, conditional, never }
    public enum Resize: String, Codable, Sendable { case none, below, above, always }
    public enum OutputDevice: String, Codable, Sendable { case monitor, tv43, tv169, auto }
    public enum AutoRotate: String, Codable, Sendable { case none, quarter, threeQuarter }
    public enum SubtitleStereo: String, Codable, Sendable { case off, sbs, tab }
    /// A shader that was left out of the chain, and why.
    public struct ShaderFailure: Equatable, Sendable {
        public let id: String
        public let reason: String
    }

    /// Persisted choices.
    public struct Preferences: Codable, Equatable, Sendable {
        public var stereoMode: StereoMode = .off
        public var stereoInput: StereoInput = .sbs
        public var stereoFullResolution = false
        public var stereoSwap = false
        public var stereoFromFileName = true
        public var stereoOutput = 9                      // index into stereoOutputs (Dubois red/cyan)
        public var rightImageOffset = [0, 0]             // px, x/y
        public var subtitleStereo: SubtitleStereo = .off
        public var subtitleStereoFromFileName = true
        public var subtitleScaleAfter = true
        public var subtitleDepth = 0                     // px of horizontal disparity
        public var subtitleLift = 0                      // px above the default margin
        public var imageGate: ImageGate = .always
        public var imageFilters: [String] = []
        public var resize: Resize = .none
        public var resizeTarget = [1920, 1080]
        public var bottomMarginPercent = 0
        public var bottomMarginOnlyWithSubtitles = false
        public var pixelUnits = false
        public var screenMargins = [0.0, 0.0, 0.0, 0.0]  // top, left, bottom, right (ratio)
        public var screenMarginsFullscreenOnly = false
        public var keepAspect = true
        public var keepAspectWindow = true
        public var outputDevice: OutputDevice = .auto
        public var forceSubtitleMargins = false
        public var reserveSubtitleLines = 0              // 0 off, 1–3 lines, 4 = all available space
        public var reserveWithoutSubtitles = false
        public var autoRotate: AutoRotate = .none
        public var preShadersEnabled = true
        public var postShadersEnabled = true
        public var preShaders: [String] = []
        public var postShaders: [String] = []
        /// Adjusted `#define` values per shader id (see `MPVShaderTunable`). Absent for shaders left at their
        /// defaults; the sharpening family starts at the standard level when nothing is stored.
        public var shaderTunables: [String: [String: Double]]?
        public var visualization = false
        public var albumArt = true
        public var hdrPQCorrection = true
        public var cropStretch = "none"                  // none | stretch:<ratio> | crop:<ratio>
        public var framePresets: [String: [Double]] = [:] // name → scaleX, scaleY, panX, panY
        public var textSubtitlesInside = false
        public var bitmapSubtitlesOutside = false
        public var subtitlesAtBottom = false
        public init() {}
        public init(from decoder: Decoder) throws {
            // Missing keys keep their defaults so new options never discard saved choices.
            let defaults = Preferences()
            let c = try decoder.container(keyedBy: CodingKeys.self)
            func v<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T { (try? c.decodeIfPresent(T.self, forKey: key)) ?? fallback }
            stereoMode = v(.stereoMode, defaults.stereoMode); stereoInput = v(.stereoInput, defaults.stereoInput)
            stereoFullResolution = v(.stereoFullResolution, defaults.stereoFullResolution); stereoSwap = v(.stereoSwap, defaults.stereoSwap)
            stereoFromFileName = v(.stereoFromFileName, defaults.stereoFromFileName); stereoOutput = v(.stereoOutput, defaults.stereoOutput)
            rightImageOffset = v(.rightImageOffset, defaults.rightImageOffset); subtitleStereo = v(.subtitleStereo, defaults.subtitleStereo)
            subtitleStereoFromFileName = v(.subtitleStereoFromFileName, defaults.subtitleStereoFromFileName)
            subtitleScaleAfter = v(.subtitleScaleAfter, defaults.subtitleScaleAfter); subtitleDepth = v(.subtitleDepth, defaults.subtitleDepth)
            subtitleLift = v(.subtitleLift, defaults.subtitleLift); imageGate = v(.imageGate, defaults.imageGate)
            imageFilters = v(.imageFilters, defaults.imageFilters); resize = v(.resize, defaults.resize); resizeTarget = v(.resizeTarget, defaults.resizeTarget)
            bottomMarginPercent = v(.bottomMarginPercent, defaults.bottomMarginPercent)
            bottomMarginOnlyWithSubtitles = v(.bottomMarginOnlyWithSubtitles, defaults.bottomMarginOnlyWithSubtitles)
            pixelUnits = v(.pixelUnits, defaults.pixelUnits); screenMargins = v(.screenMargins, defaults.screenMargins)
            screenMarginsFullscreenOnly = v(.screenMarginsFullscreenOnly, defaults.screenMarginsFullscreenOnly)
            keepAspect = v(.keepAspect, defaults.keepAspect); keepAspectWindow = v(.keepAspectWindow, defaults.keepAspectWindow)
            outputDevice = v(.outputDevice, defaults.outputDevice); forceSubtitleMargins = v(.forceSubtitleMargins, defaults.forceSubtitleMargins)
            reserveSubtitleLines = v(.reserveSubtitleLines, defaults.reserveSubtitleLines)
            reserveWithoutSubtitles = v(.reserveWithoutSubtitles, defaults.reserveWithoutSubtitles); autoRotate = v(.autoRotate, defaults.autoRotate)
            preShadersEnabled = v(.preShadersEnabled, defaults.preShadersEnabled); postShadersEnabled = v(.postShadersEnabled, defaults.postShadersEnabled)
            preShaders = v(.preShaders, defaults.preShaders); postShaders = v(.postShaders, defaults.postShaders)
            shaderTunables = v(.shaderTunables, defaults.shaderTunables)
            visualization = v(.visualization, defaults.visualization); albumArt = v(.albumArt, defaults.albumArt)
            hdrPQCorrection = v(.hdrPQCorrection, defaults.hdrPQCorrection); cropStretch = v(.cropStretch, defaults.cropStretch)
            framePresets = v(.framePresets, defaults.framePresets); textSubtitlesInside = v(.textSubtitlesInside, defaults.textSubtitlesInside)
            bitmapSubtitlesOutside = v(.bitmapSubtitlesOutside, defaults.bitmapSubtitlesOutside); subtitlesAtBottom = v(.subtitlesAtBottom, defaults.subtitlesAtBottom)
        }
    }

    nonisolated public static let stereoOutputs = ["sbs2l", "ab2l", "ml", "mr", "irl", "icl", "arcg", "arch", "arcc", "arcd",
                                       "agmg", "agmh", "agmc", "agmd", "aybg", "aybh", "aybc", "aybd", "arbg", "argg", "al"]
    nonisolated public static let imageFilterOrder = ["soften", "autoLevel", "levels", "deblock", "gradualDenoise", "temporalDenoise",
                                          "offset", "warpSharp", "frameDouble"]
    static let defaultsKey = "flayer.video.commands.v1"

    public private(set) var preferences: Preferences
    public private(set) var nullRenderer = false
    public private(set) var isFullscreen = false
    /// Extra bottom margin the frontend wants in full screen (keeps the picture clear of controls).
    public private(set) var frontendBottomMargin = 0.0
    private weak var coordinator: PlaybackCoordinator?
    private let defaults: UserDefaults
    /// Where tunable shader copies go; nil means the user's cache folder. Tests inject a temporary folder.
    private let shaderCacheRoot: URL?
    /// Shaders of the current stacks that could not be loaded, with the reason. Playback continues without them.
    public private(set) var shaderFailures: [ShaderFailure] = []
    private var announcedShaderFailures: [ShaderFailure] = []
    private var plannedShaderFailuresTold = Set<String>()
    private var subtitlesHidden = false
    private var rotationBeforeAutomatic: Int?
    /// A new open or a new mode gets one decision. A manual turn also settles it, even before metadata arrives.
    private var rotationRequest: (generation: UInt64, mode: AutoRotate, waiting: Bool)?
    private var writingAutomaticAngle = false

    public init(coordinator: PlaybackCoordinator, defaults: UserDefaults = .standard, shaderCacheRoot: URL? = nil) {
        self.coordinator = coordinator
        self.defaults = defaults
        self.shaderCacheRoot = shaderCacheRoot
        if let data = defaults.data(forKey: Self.defaultsKey), let stored = try? JSONDecoder().decode(Preferences.self, from: data) {
            preferences = stored
        } else {
            preferences = Preferences()
        }
    }

    private var services: CommandMPVServices? { coordinator?.commandRuntime?.mpvServices }
    var coordinatorForEffects: PlaybackCoordinator? { coordinator }
    var mpvServicesForEffects: CommandMPVServices? { services }

    /// Chooses the picture effects for the open media (see `PictureEffectController`); off until the
    /// preferences store attaches settings, and out of the way in custom mode.
    lazy var pictureEffects: PictureEffectController = {
        let controller = PictureEffectController(host: CoordinatorPictureEffectHost(video: self), power: SystemPictureEffectPower(),
                                                 scheduler: LivePictureEffectScheduler())
        controller.onPlanChange = { [weak self] in self?.changes.count &+= 1 }
        return controller
    }()

    /// Counts preference changes so SwiftUI views showing them (such as the shader stacks) refresh.
    public let changes = FlayerVideoPreferenceChanges()

    func update(_ change: (inout Preferences) -> Void) {
        change(&preferences)
        changes.count &+= 1
        if let data = try? JSONEncoder().encode(preferences) { defaults.set(data, forKey: Self.defaultsKey) }
    }

    // MARK: Media facts

    private var media: FlayerMediaInfo? { coordinator?.model.media }
    private var videoSize: (width: Int, height: Int)? {
        guard let w = media?.width, let h = media?.height, w > 0, h > 0 else { return nil }
        return (w, h)
    }
    private var hasSubtitles: Bool { coordinator?.model.selectedTracks[.subtitle] != nil }

    /// 3D layout announced by a file name ("Movie.3D.HSBS.mkv", "x_TAB_.mp4" …).
    nonisolated public static func stereoHint(fileName: String) -> (input: StereoInput, full: Bool)? {
        let name = fileName.uppercased().replacingOccurrences(of: "-", with: "").replacingOccurrences(of: "_", with: ".")
            .replacingOccurrences(of: " ", with: ".")
        let tokens = Set(name.split(separator: ".").map(String.init))
        if !tokens.isDisjoint(with: ["FSBS", "FULLSBS"]) { return (.sbs, true) }
        if !tokens.isDisjoint(with: ["FTAB", "FULLTAB", "FOU", "FULLOU"]) { return (.tab, true) }
        if !tokens.isDisjoint(with: ["SBS", "HSBS", "HALFSBS", "3DSBS", "LR"]) { return (.sbs, false) }
        if !tokens.isDisjoint(with: ["TAB", "HTAB", "HALFTAB", "OU", "HOU", "HALFOU", "3DTAB", "3DOU"]) { return (.tab, false) }
        return nil
    }

    private var fileHint: (input: StereoInput, full: Bool)? {
        guard let url = media?.sourceURL else { return nil }
        return Self.stereoHint(fileName: url.lastPathComponent)
    }

    public var stereoActive: Bool {
        switch preferences.stereoMode {
        case .off: return false
        case .always: return effectiveStereoInput != .flat
        case .auto: return fileHint != nil && effectiveStereoInput != .flat
        }
    }

    private var effectiveStereoInput: StereoInput {
        (preferences.stereoFromFileName ? fileHint?.input : nil) ?? preferences.stereoInput
    }

    // MARK: Fragments (pure, unit-tested)

    nonisolated public static func stereoFragment(input: StereoInput, full: Bool, swap: Bool, outputIndex: Int, rightOffset: [Int]) -> String? {
        guard input != .flat, stereoOutputs.indices.contains(outputIndex) else { return nil }
        let base = input == .sbs ? (full ? "sbs" : "sbs2") : (full ? "ab" : "ab2")
        let inCode = base + (swap ? "r" : "l")
        let outCode = stereoOutputs[outputIndex]
        var chain: [String] = []
        let dx = rightOffset.first ?? 0, dy = rightOffset.count > 1 ? rightOffset[1] : 0
        if dx != 0 || dy != 0 {
            let m = max(abs(dx), abs(dy))
            let shift = "pad=iw+\(2 * m):ih+\(2 * m):\(m + dx):\(m + dy),crop=iw-\(2 * m):ih-\(2 * m):\(m):\(m)"
            if input == .sbs {
                chain.append("split[fs_a][fs_b];[fs_a]crop=iw/2:ih:0:0[fs_l];[fs_b]crop=iw/2:ih:iw/2:0,\(shift)[fs_r];[fs_l][fs_r]hstack")
            } else {
                chain.append("split[fs_a][fs_b];[fs_a]crop=iw:ih/2:0:0[fs_l];[fs_b]crop=iw:ih/2:0:ih/2,\(shift)[fs_r];[fs_l][fs_r]vstack")
            }
        }
        if inCode != outCode { chain.append("stereo3d=\(inCode):\(outCode)") }
        return chain.isEmpty ? nil : chain.joined(separator: ",")
    }

    nonisolated public static func imageFragment(_ filters: [String], fps: Double?) -> String? {
        let parts = imageFilterOrder.filter(filters.contains).compactMap { name -> String? in
            switch name {
            case "soften": return "gblur=sigma=0.8"
            case "autoLevel": return "normalize=blackpt=black:whitept=white:smoothing=30"
            case "levels": return "colorlevels=rimin=0.0627:gimin=0.0627:bimin=0.0627:rimax=0.922:gimax=0.922:bimax=0.922"
            case "deblock": return "deblock=filter=weak:block=8"
            case "gradualDenoise": return "hqdn3d=2:1.5:3:2.25"
            case "temporalDenoise": return "atadenoise"
            case "offset": return "chromashift=cbh=-1:crh=-1"
            case "warpSharp": return "cas=strength=0.6"
            case "frameDouble":
                guard let fps, fps.isFinite, fps > 0, fps <= 60 else { return nil }
                return "framerate=fps=\(String(format: "%.6g", fps * 2))"
            default: return nil
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: ",")
    }

    nonisolated public static func resizeFragment(_ mode: Resize, width: Int, height: Int, target: [Int]) -> String? {
        guard target.count == 2, target[0] >= 16, target[1] >= 16, width > 0, height > 0 else { return nil }
        let smaller = width < target[0] && height < target[1]
        let larger = width > target[0] || height > target[1]
        switch mode {
        case .none: return nil
        case .below where !smaller: return nil
        case .above where !larger: return nil
        default: return "scale=w=\(target[0]):h=\(target[1]):force_original_aspect_ratio=decrease:flags=lanczos"
        }
    }

    /// Per-eye burned-in subtitles after a half-SBS/TAB output (libass via lavfi `subtitles`).
    nonisolated public static func subtitleStereoFragment(mode: SubtitleStereo, path: String, streamIndex: Int?, width: Int, height: Int,
                                                          scaleAfter: Bool, depth: Int, lift: Int, fontsDirectory: String? = nil) -> String? {
        guard mode != .off, width > 0, height > 0, !path.isEmpty else { return nil }
        let eyeW = mode == .sbs ? width / 2 : width, eyeH = mode == .tab ? height / 2 : height
        let original = scaleAfter ? ":original_size=\(width)x\(height)" : ""
        let stream = streamIndex.map { ":si=\($0)" } ?? ""
        let filename = AudioFilterGraph.option("filename", path)
        let fonts = fontsDirectory.map { ":" + AudioFilterGraph.option("fontsdir", $0) } ?? ""
        let margin = max(0, 20 + lift)
        let d = max(-200, min(200, depth))
        func eye(_ shift: Int) -> String {
            let left = max(0, 20 + shift), right = max(0, 20 - shift)
            return "subtitles=\(filename)\(stream)\(original)\(fonts):force_style=MarginV=\(margin)\\,MarginL=\(left)\\,MarginR=\(right)"
        }
        if mode == .sbs {
            return "split[fss_a][fss_b];[fss_a]crop=\(eyeW):\(eyeH):0:0,\(eye(d))[fss_l];[fss_b]crop=\(eyeW):\(eyeH):\(eyeW):0,\(eye(-d))[fss_r];[fss_l][fss_r]hstack"
        }
        return "split[fss_a][fss_b];[fss_a]crop=\(eyeW):\(eyeH):0:0,\(eye(d))[fss_l];[fss_b]crop=\(eyeW):\(eyeH):0:\(eyeH),\(eye(-d))[fss_r];[fss_l][fss_r]vstack"
    }

    /// Bottom/top/left/right margin ratios and vertical alignment for the current state.
    nonisolated public static func margins(_ p: Preferences, hasSubtitles: Bool, fullscreen: Bool, frontend: Double) -> (top: Double, left: Double, bottom: Double, right: Double, alignBottom: Bool) {
        let screen = (!p.screenMarginsFullscreenOnly || fullscreen) ? p.screenMargins : [0, 0, 0, 0]
        let base = p.bottomMarginPercent > 0 && (!p.bottomMarginOnlyWithSubtitles || hasSubtitles) ? Double(p.bottomMarginPercent) / 100 : 0
        let reserveActive = p.reserveSubtitleLines > 0 && (hasSubtitles || p.reserveWithoutSubtitles)
        let reserve = reserveActive && p.reserveSubtitleLines <= 3 ? Double(p.reserveSubtitleLines) * 0.09 : 0
        let bottom = min(0.6, screen[2] + max(base, reserve, frontend))
        return (min(0.4, screen[0]), min(0.4, screen[1]), bottom, min(0.4, screen[3]), reserveActive && p.reserveSubtitleLines == 4)
    }

    // MARK: Application

    /// Re-evaluates per-file conditions after an open.
    public func mediaDidOpen() async {
        nullRenderer = false
        await applyAll()
        await pictureEffects.fileDidOpen()
    }

    public func applyAll() async {
        try? await applyStereo()
        try? await applyImageFilters()
        try? await applyResize()
        try? await applyMargins()
        try? await applyAspect()
        // While smart selection is in charge the controller applies the shaders once it knows the picture.
        if !pictureEffects.isControlling { try? await applyShaders() }
        if media?.isAudioOnly == true { try? await applyVisualization() }
    }

    public func applyStereo() async throws {
        guard let services, services.isAvailable else { return }
        var fragment: String?
        var outputIsHalf = false
        if stereoActive {
            let hint = preferences.stereoFromFileName ? fileHint : nil
            fragment = Self.stereoFragment(input: effectiveStereoInput, full: hint?.full ?? preferences.stereoFullResolution,
                                           swap: preferences.stereoSwap, outputIndex: preferences.stereoOutput,
                                           rightOffset: preferences.rightImageOffset)
            outputIsHalf = preferences.stereoOutput <= 1
        }
        var subtitleMode = preferences.subtitleStereo
        if subtitleMode == .off, preferences.subtitleStereoFromFileName, fileHint != nil, stereoActive, outputIsHalf {
            subtitleMode = preferences.stereoOutput == 0 ? .sbs : .tab
        }
        // Burn-in uses lavfi `subtitles`, which exists only in an FFmpeg built with libass. Without it
        // the graph cannot be built, so subtitles stay on the normal path and an explicit choice is reported.
        var burnInMissing = false
        if subtitleMode != .off, MPVBackend.lavfiFilterAvailable("subtitles") == false {
            burnInMissing = preferences.subtitleStereo != .off
            subtitleMode = .off
        }
        if subtitleMode != .off, let burned = await subtitleStereoBurnIn(mode: subtitleMode) {
            fragment = [fragment, burned].compactMap { $0 }.joined(separator: ",")
            if !subtitlesHidden { try? await services.set("sub-visibility", flag: false); subtitlesHidden = true }
        } else if subtitlesHidden {
            try? await services.set("sub-visibility", flag: true); subtitlesHidden = false
        }
        try await services.setVideoFilter("90-stereo3d", fragment)
        if burnInMissing {
            throw FlayerError(category: .engineUnavailable, message: FL("3D 字幕需要带 libass 的 FFmpeg：当前 FFmpeg 没有 subtitles 滤镜，字幕按普通方式显示"))
        }
    }

    private func subtitleStereoBurnIn(mode: SubtitleStereo) async -> String? {
        guard let c = coordinator, let core = c.mpv, let selected = c.model.selectedTracks[.subtitle], let id = Int(selected.raw),
              let size = videoSize else { return nil }
        let tracks = await core.playbackSnapshot().tracks.filter { $0.kind == "sub" }
        guard let track = tracks.first(where: { $0.id == id }) else { return nil }
        let image: Set<String> = ["hdmv_pgs_subtitle", "dvd_subtitle", "dvb_subtitle"]
        guard !image.contains(track.codec.lowercased()) else { return nil }
        let path: String, index: Int?
        if track.external, let file = track.externalFilename {
            path = file; index = nil
        } else if let source = media?.sourceURL, source.isFileURL {
            path = source.path
            index = tracks.filter { !$0.external }.sorted { ($0.ffIndex ?? $0.id) < ($1.ffIndex ?? $1.id) }.firstIndex { $0.id == id }
        } else { return nil }
        let fonts = MPVBackend.subtitleFontsDirectory(near: [URL(fileURLWithPath: path)] + (media?.sourceURL.map { $0.isFileURL ? [$0] : [] } ?? []))
        return Self.subtitleStereoFragment(mode: mode, path: path, streamIndex: index, width: size.width, height: size.height,
                                           scaleAfter: preferences.subtitleScaleAfter, depth: preferences.subtitleDepth, lift: preferences.subtitleLift,
                                           fontsDirectory: fonts?.path)
    }

    public var imageFiltersActive: Bool {
        switch preferences.imageGate {
        case .always: return true
        case .never: return false
        case .conditional: return (videoSize?.height ?? 0) <= 1080 && media?.hdr == .sdr
        }
    }

    public func applyImageFilters() async throws {
        guard let services, services.isAvailable else { return }
        let fragment = imageFiltersActive ? Self.imageFragment(preferences.imageFilters, fps: media?.framesPerSecond) : nil
        try await services.setVideoFilter("40-video-image", fragment)
    }

    public func applyResize() async throws {
        guard let services, services.isAvailable else { return }
        let fragment = videoSize.flatMap { Self.resizeFragment(preferences.resize, width: $0.width, height: $0.height, target: preferences.resizeTarget) }
        try await services.setVideoFilter("30-resize", fragment)
    }

    public func applyMargins() async throws {
        guard let services, services.isAvailable else { return }
        let m = Self.margins(preferences, hasSubtitles: hasSubtitles, fullscreen: isFullscreen, frontend: frontendBottomMargin)
        try await services.set("video-margin-ratio-top", number: m.top)
        try await services.set("video-margin-ratio-left", number: m.left)
        try await services.set("video-margin-ratio-bottom", number: m.bottom)
        try await services.set("video-margin-ratio-right", number: m.right)
        try await services.set("video-align-y", number: m.alignBottom ? -1 : 0)
        let p = preferences
        try await services.set("sub-use-margins", flag: !p.textSubtitlesInside)
        try await services.set("sub-ass-force-margins", flag: (p.forceSubtitleMargins || p.subtitlesAtBottom) && !p.textSubtitlesInside)
        try await services.set("stretch-image-subs-to-screen", flag: p.bitmapSubtitlesOutside)
        if p.subtitlesAtBottom { try await services.set("sub-pos", number: 100) }
    }

    public func applyAspect() async throws {
        guard let services, services.isAvailable else { return }
        try await services.set("keepaspect", flag: preferences.keepAspect)
        try await services.set("keepaspect-window", flag: preferences.keepAspectWindow)
        let monitor: String
        switch preferences.outputDevice {
        case .monitor: monitor = "0"
        case .tv43: monitor = "1.333333"
        case .tv169: monitor = "1.777778"
        case .auto: monitor = "0"
        }
        try await services.set("monitoraspect", monitor)
    }

    /// Paths of the shaders mpv gets, in order. A shader that cannot be resolved is left out and recorded in
    /// `shaderFailures` by `applyShaders`.
    public var shaderPaths: [String] { resolveShaderStacks().paths }

    private func resolveShaderStacks() -> (paths: [String], failures: [ShaderFailure]) {
        // Smart selection supplies its own list; the user's stacks apply in custom mode and stay stored either way.
        let ids: [String], stored: [String: [String: Double]]
        if let chosen = pictureEffects.shaderOverride {
            ids = chosen.ids; stored = chosen.tunables
        } else {
            ids = (preferences.preShadersEnabled ? preferences.preShaders : []) + (preferences.postShadersEnabled ? preferences.postShaders : [])
            stored = preferences.shaderTunables ?? [:]
        }
        var paths: [String] = []
        var failures: [ShaderFailure] = []
        for id in ids {
            do {
                let values = MPVShaderLibrary.effectiveTunables(id, stored: stored[id])
                paths.append(try MPVShaderLibrary.resolve(id, tunables: values, cacheRoot: shaderCacheRoot).path)
            } catch {
                let reason = (error as? FlayerError)?.message ?? error.localizedDescription
                if !failures.contains(where: { $0.id == id }) { failures.append(ShaderFailure(id: id, reason: reason)) }
            }
        }
        return (paths, failures)
    }

    /// Resolves both stacks, records what failed and tells the user once per change of the failing set.
    @discardableResult
    func refreshShaderStacks() -> [String] {
        let result = resolveShaderStacks()
        if result.failures != shaderFailures { shaderFailures = result.failures; changes.count &+= 1 }
        if result.failures != announcedShaderFailures {
            announcedShaderFailures = result.failures
            // A shader the smart selection picked and had to drop is told once per run of the app, not once per file.
            let tell = pictureEffects.isControlling ? result.failures.filter { plannedShaderFailuresTold.insert($0.id).inserted } : result.failures
            if !tell.isEmpty {
                let names = FlayerL10n.list(tell.map { MPVShaderLibrary.displayName($0.id) })
                coordinator?.commandRuntime?.notify(FL("有 \(tell.count) 个着色器无法载入，已跳过：\(names)"))
            }
        }
        return result.paths
    }

    /// The sharpening level of a shader: the stored values, else the standard level.
    public func sharpenLevel(of id: String) -> ShaderSharpenLevel? {
        guard MPVShaderLibrary.supportsSharpenLevels(id) else { return nil }
        return ShaderSharpenLevel.matching(MPVShaderLibrary.effectiveTunables(id, stored: preferences.shaderTunables?[id]))
    }

    public func setSharpenLevel(_ level: ShaderSharpenLevel, for id: String) {
        guard MPVShaderLibrary.supportsSharpenLevels(id) else { return }
        update { $0.shaderTunables = ($0.shaderTunables ?? [:]).merging([id: level.tunables]) { _, new in new } }
    }

    public func applyShaders(reload: Bool = false) async throws {
        let paths = refreshShaderStacks()
        guard let c = coordinator, let core = services?.activeCore, !c.configuration.softwareRendering else { return }
        if reload { try await core.setStringListProperty("glsl-shaders", values: []) }
        try await core.setStringListProperty("glsl-shaders", values: paths)
    }

    /// The inspector's preset picker fills the pre-resize stack. A choice of the user (the default) switches
    /// picture effects to custom mode so the stack takes effect; restoring settings does not.
    public func setPreResizePreset(_ preset: FlayerShaderPreset?, userInitiated: Bool = true) async throws {
        if userInitiated { pictureEffects.userEditedShaderChain() }
        update { $0.preShaders = preset?.shaderIDs ?? []; $0.preShadersEnabled = true }
        try await applyShaders()
    }

    /// Writes the scaler and deband options of a picture-effect plan; without a plan the quality tier's
    /// options and the manual deband toggle return.
    func writePictureEffectOptions(_ plan: PictureEffectPlan?) async {
        guard let services, services.isAvailable, let c = coordinator, !c.configuration.softwareRendering else { return }
        guard let plan else {
            try? await c.advancedMedia.applyQualityPreset(c.configuration.videoQuality)
            let manual = c.currentVideoAdjustments.deband
            try? await services.set("deband", flag: manual)
            if manual { for mutation in MPVDebandSet.standard.mutations { await writeDeband(mutation, services) } }
            return
        }
        try? await services.set("scale", plan.options.scale)
        try? await services.set("cscale", plan.options.cscale)
        // The manual 去色带 toggle still wins: it keeps the standard set, and switches deband on by itself.
        let manual = c.currentVideoAdjustments.deband
        let set = manual ? MPVDebandSet.standard : plan.options.debandSet
        try? await services.set("deband", flag: manual || plan.options.deband)
        if let set { for mutation in set.mutations { await writeDeband(mutation, services) } }
    }

    private func writeDeband(_ mutation: MPVPropertyMutation, _ services: CommandMPVServices) async {
        if case .string(let name, let value) = mutation { try? await services.set(name, value) }
    }

    public func applyVisualization() async throws {
        guard let services, services.isAvailable else { return }
        if preferences.visualization, media?.isAudioOnly == true {
            let aid = await services.string("aid").flatMap { Int($0) } ?? 1
            try await services.set("lavfi-complex", "[aid\(aid)]asplit[ao][fv];[fv]showcqt=s=1280x720:fps=30:count=2[vo]")
        } else {
            try await services.set("lavfi-complex", "")
        }
        try await services.set("audio-display", preferences.albumArt ? "embedded-first" : "no")
    }

    public func setNullRenderer(_ on: Bool) async throws {
        guard let services, services.isAvailable else { return }
        nullRenderer = on
        try await services.set("vid", on ? "no" : "auto")
    }

    /// Off makes mpv write PQ / BT.2020 instead of tone mapping; applyColor tags the mpv layer
    /// ITU-R 2100 PQ for that, so the picture is decoded by Core Animation rather than shown as SDR.
    public func setHDRPQCorrection(_ on: Bool) async throws {
        guard let media = coordinator?.advancedMedia else { return }
        update { $0.hdrPQCorrection = on }
        var color = media.color
        if on {
            if color.targetTransfer == .pq { color.targetTransfer = .automatic; color.targetPrimaries = .automatic }
        } else {
            color.targetTransfer = .pq; color.targetPrimaries = .bt2020
        }
        try await media.applyColor(color)
    }

    public func setFullscreen(_ fullscreen: Bool, clearBottom: Double) async {
        isFullscreen = fullscreen
        frontendBottomMargin = fullscreen ? clearBottom : 0
        try? await applyMargins()
    }

    public func subtitleSelectionChanged() async {
        try? await applyMargins()
        if preferences.subtitleStereo != .off || stereoActive { try? await applyStereo() }
    }

    // MARK: Geometry

    private func step(_ size: Int?) -> Double {
        guard preferences.pixelUnits, let size, size > 0 else { return 0.01 }
        return 1 / Double(size)
    }

    public func adjustGeometry(_ change: (inout AdvancedVideoGeometry, _ stepX: Double, _ stepY: Double) -> Void) async throws {
        guard let media = coordinator?.advancedMedia else { return }
        var geometry = media.geometry
        change(&geometry, step(videoSize?.width), step(videoSize?.height))
        geometry.scaleX = min(max(geometry.scaleX, 0.1), 10)
        geometry.scaleY = min(max(geometry.scaleY, 0.1), 10)
        geometry.panX = min(max(geometry.panX, -3), 3)
        geometry.panY = min(max(geometry.panY, -3), 3)
        try await media.applyGeometry(geometry)
    }

    /// "crop:1.7778", "stretch:2.35" or "none".
    public func applyCropStretch(_ value: String) async throws {
        guard let c = coordinator else { return }
        let parts = value.split(separator: ":")
        let ratio = parts.count == 2 ? Double(parts[1]) : nil
        var adjustments = c.currentVideoAdjustments
        var geometry = c.advancedMedia.geometry
        switch parts.first {
        case "stretch":
            adjustments.aspectRatio = ratio; geometry.crop = nil
        case "crop":
            adjustments.aspectRatio = nil
            if let ratio, let size = videoSize {
                let source = Double(size.width) / Double(size.height)
                if source > ratio {
                    let w = Int((Double(size.height) * ratio).rounded()) & ~1
                    geometry.crop = AdvancedCropRect(x: (size.width - w) / 2, y: 0, width: w, height: size.height)
                } else {
                    let h = Int((Double(size.width) / ratio).rounded()) & ~1
                    geometry.crop = AdvancedCropRect(x: 0, y: (size.height - h) / 2, width: size.width, height: h)
                }
            }
        default:
            adjustments.aspectRatio = nil; geometry.crop = nil
        }
        update { $0.cropStretch = value }
        c.setVideoAdjustments(adjustments)
        try await c.advancedMedia.applyGeometry(geometry)
    }

    public func toggleRotation() {
        guard let c = coordinator else { return }
        var adjustments = c.currentVideoAdjustments
        adjustments.rotationDegrees = adjustments.rotationDegrees == 90 ? 0 : 90
        c.setVideoAdjustments(adjustments)
    }

    /// Called only for an actual angle change accepted by the coordinator, not brightness, zoom, etc.
    func rotationDidChange() {
        guard !writingAutomaticAngle, let c = coordinator else { return }
        rotationBeforeAutomatic = nil
        if preferences.autoRotate != .none { rotationRequest = (c.generation, preferences.autoRotate, false) }
    }

    func sourceOrientationArrived() {
        guard let request = rotationRequest, request.waiting, request.generation == coordinator?.generation,
              request.mode == preferences.autoRotate else { return }
        try? applyAutoRotate()
    }

    func applyAutoRotate() throws {
        guard let c = coordinator else { return }
        let mode = preferences.autoRotate
        var adjustments = c.currentVideoAdjustments
        if mode == .none {
            rotationRequest = nil
            guard let previous = rotationBeforeAutomatic else { return }
            adjustments.rotationDegrees = previous
            // The next open can drop a geometry transaction issued with no film. Repeat the restore at commit.
            if media != nil { rotationBeforeAutomatic = nil }
        } else {
            if let request = rotationRequest, request.generation == c.generation, request.mode == mode, !request.waiting { return }
            guard let portrait = c.sourceIsPortrait else {
                rotationRequest = (c.generation, mode, true)
                return
            }
            rotationRequest = (c.generation, mode, false)
            if rotationBeforeAutomatic == nil { rotationBeforeAutomatic = adjustments.rotationDegrees }
            switch mode {
            case .none: return
            case .quarter: adjustments.rotationDegrees = portrait ? 90 : 0
            case .threeQuarter: adjustments.rotationDegrees = portrait ? 270 : 180
            }
        }
        writingAutomaticAngle = true
        defer { writingAutomaticAngle = false }
        c.setVideoAdjustments(adjustments)
    }

    public func saveFramePreset(_ name: String) {
        guard let geometry = coordinator?.advancedMedia.geometry else { return }
        update { $0.framePresets[name] = [geometry.scaleX, geometry.scaleY, geometry.panX, geometry.panY] }
    }

    public func applyFramePreset(_ name: String) async throws {
        guard let values = preferences.framePresets[name], values.count == 4 else { return }
        try await adjustGeometry { g, _, _ in g.scaleX = values[0]; g.scaleY = values[1]; g.panX = values[2]; g.panY = values[3] }
    }
}
