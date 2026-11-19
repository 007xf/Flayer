import AppKit
import Foundation
import ImageIO
import Testing
@testable import Flayer

private struct UppercasingTranslator: SubtitleTextTranslating {
    func translate(_ text: String, sourceLanguage: String, targetLanguage: String) async throws -> String { text.uppercased() }
}

/// Gated acceptance for styled subtitles rendered by libass through the real coordinator:
/// positioned colours, moves, fades, blur, drawings, karaoke, the sub-ass-override modes,
/// the subtitle-including snapshot, styled SRT/WebVTT and the AVFoundation → mpv switch.
/// Pixels are read from the 960x540 software-render surface (no window, no audio).
@Suite("Styled subtitles render through libass", .serialized)
@MainActor
struct StyledSubtitleRenderingTests {
    private static let enabled = ProcessInfo.processInfo.environment["FLAYER_NATIVE_COMMAND_ACCEPTANCE"] == "1"
        && FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/ffmpeg")
        && MPVBackend.defaultLibraryCandidates.contains { FileManager.default.fileExists(atPath: $0) }

    static let styledASS = #"""
    [Script Info]
    ScriptType: v4.00+
    PlayResX: 960
    PlayResY: 540
    ScaledBorderAndShadow: yes
    WrapStyle: 2

    [V4+ Styles]
    Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
    Style: Block,Flayer Fixture Block,60,&H00FFFFFF,&H0000FF00,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,0,0,5,10,10,10,1
    Style: Plain,Arial,48,&H000000FF,&H000000FF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,0,0,2,10,10,10,1

    [Events]
    Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
    Dialogue: 0,0:00:00.00,0:00:05.00,Block,,0,0,0,,{\pos(120,90)\1c&H0000FF&}\#u{E000}
    Dialogue: 0,0:00:00.00,0:00:05.00,Block,,0,0,0,,{\move(300,460,660,460,0,4000)}\#u{E000}
    Dialogue: 0,0:00:00.00,0:00:05.00,Block,,0,0,0,,{\pos(840,90)\fad(2000,0)\1c&HFF0000&}\#u{E000}
    Dialogue: 0,0:00:00.00,0:00:05.00,Block,,0,0,0,,{\pos(120,300)}\#u{E000}
    Dialogue: 0,0:00:00.00,0:00:05.00,Block,,0,0,0,,{\pos(260,300)\blur6}\#u{E000}
    Dialogue: 0,0:00:00.00,0:00:05.00,Block,,0,0,0,,{\an7\pos(520,240)\1c&H00FFFF&\p1}m 0 0 l 80 0 80 50 0 50{\p0}
    Dialogue: 0,0:00:00.00,0:00:05.00,Block,,0,0,0,,{\pos(420,330)}{\k100}\#u{E000}{\k200}\#u{E000}
    Dialogue: 0,0:00:00.00,0:00:05.00,Plain,,0,0,0,,HHHH
    """#

    /// One 960x540 RGB(A) frame with simple region statistics.
    struct Frame {
        let width: Int, height: Int
        let rgba: [UInt8]
        init(_ frame: MPVSoftwareFrame) { width = frame.width; height = frame.height; rgba = [UInt8](frame.rgba) }
        init?(png url: URL) {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
            width = image.width; height = image.height
            var pixels = [UInt8](repeating: 0, count: width * height * 4)
            guard let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            rgba = pixels
        }
        func pixel(_ x: Int, _ y: Int) -> (r: Int, g: Int, b: Int) {
            let i = (y * width + x) * 4
            return (Int(rgba[i]), Int(rgba[i + 1]), Int(rgba[i + 2]))
        }
        func points(_ xs: ClosedRange<Int>, _ ys: ClosedRange<Int>) -> [(x: Int, y: Int)] {
            ys.clamped(to: 0...(height - 1)).flatMap { y in xs.clamped(to: 0...(width - 1)).map { (x: $0, y: y) } }
        }
        func fraction(_ xs: ClosedRange<Int>, _ ys: ClosedRange<Int>, _ test: ((r: Int, g: Int, b: Int)) -> Bool) -> Double {
            let all = points(xs, ys)
            return Double(all.filter { test(pixel($0.x, $0.y)) }.count) / Double(max(1, all.count))
        }
        func count(_ xs: ClosedRange<Int>, _ ys: ClosedRange<Int>, _ test: ((r: Int, g: Int, b: Int)) -> Bool) -> Int {
            points(xs, ys).filter { test(pixel($0.x, $0.y)) }.count
        }
        func mean(_ xs: ClosedRange<Int>, _ ys: ClosedRange<Int>, _ channel: ((r: Int, g: Int, b: Int)) -> Int) -> Double {
            let all = points(xs, ys)
            return Double(all.reduce(0) { $0 + channel(pixel($1.x, $1.y)) }) / Double(max(1, all.count))
        }
        /// Mean x of the pixels that pass `test`.
        func centroidX(_ xs: ClosedRange<Int>, _ ys: ClosedRange<Int>, _ test: ((r: Int, g: Int, b: Int)) -> Bool) -> Double? {
            let hits = points(xs, ys).filter { test(pixel($0.x, $0.y)) }
            return hits.isEmpty ? nil : Double(hits.reduce(0) { $0 + $1.x }) / Double(hits.count)
        }
    }

    nonisolated static func isRed(_ p: (r: Int, g: Int, b: Int)) -> Bool { p.r > 200 && p.g < 60 && p.b < 60 }
    nonisolated static func isGreen(_ p: (r: Int, g: Int, b: Int)) -> Bool { p.g > 180 && p.r < 80 && p.b < 80 }
    nonisolated static func isWhite(_ p: (r: Int, g: Int, b: Int)) -> Bool { p.r > 200 && p.g > 200 && p.b > 200 }
    nonisolated static func isYellow(_ p: (r: Int, g: Int, b: Int)) -> Bool { p.r > 200 && p.g > 200 && p.b < 60 }
    /// Box of `radius` around a point.
    nonisolated static func box(_ x: Int, _ y: Int, _ radius: Int) -> (ClosedRange<Int>, ClosedRange<Int>) { ((x - radius)...(x + radius), (y - radius)...(y + radius)) }

    @MainActor final class Fixture {
        let folder: URL, movie: URL, ass: URL
        let c: PlaybackCoordinator
        let runtime: CommandCatalogRuntime
        var errors: [String] = []
        private var listener: Task<Void, Never>?
        private let suite: String

        init() async throws {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-styled-subtitles-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: folder.appendingPathComponent("Fonts"), withIntermediateDirectories: true)
            movie = folder.appendingPathComponent("movie.mp4"); ass = folder.appendingPathComponent("styled.ass")
            let ffmpeg = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
            let generated = try await BackendProcess.run(executable: ffmpeg, arguments: ["-hide_banner", "-loglevel", "error", "-y",
                "-f", "lavfi", "-i", "color=c=black:s=960x540:r=25:d=6", "-c:v", "libx264", "-pix_fmt", "yuv420p", "-g", "25", movie.path])
            guard generated.status == 0 else { throw MPVBackendError.operation("FFmpeg test fixture failed") }
            try SubtitleFontTests.fixtureFont.write(to: folder.appendingPathComponent("Fonts/FlayerFixtureBlock.ttf"))
            try StyledSubtitleRenderingTests.styledASS.write(to: ass, atomically: true, encoding: .utf8)
            suite = "flayer.styled.subtitles." + UUID().uuidString
            let defaults = UserDefaults(suiteName: suite)!
            c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
                library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")), commandDefaults: defaults)
            runtime = c.commandRuntime!
            let c = c
            listener = Task { [weak self] in
                for await event in c.events { if case .error(let error) = event { self?.errors.append(error.message) } }
            }
        }

        func close() async {
            listener?.cancel()
            await c.shutdown(); c.library.close()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }

        func write(_ name: String, _ text: String) throws -> URL {
            let url = folder.appendingPathComponent(name)
            try text.write(to: url, atomically: true, encoding: .utf8)
            return url
        }

        func wait(_ seconds: Double = 6, _ predicate: () async -> Bool) async throws {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline { if await predicate() { return }; try await Task.sleep(nanoseconds: 10_000_000) }
            throw MPVBackendError.timedOut
        }

        func property(_ name: String) async -> String { (try? await c.mpv?.propertyString(name)) ?? "" }

        func expectProperty(_ name: String, _ value: String) async throws {
            do { try await wait { await property(name) == value } }
            catch { Issue.record("\(name) = \(await property(name)), expected \(value); errors: \(errors)"); throw error }
        }

        func run(_ key: String) { runtime.perform(FlayerCommandID(rawValue: "flayer.menu." + key)) }

        /// Seeks (paused) and returns the newest frame rendered after the seek settled.
        func frame(at seconds: Double) async throws -> Frame {
            let core = try #require(c.mpv)
            try await core.seek(to: seconds)
            try await wait { abs(c.model.position - seconds) < 0.05 }
            var latest: MPVSoftwareFrame?, arrived = Date()
            let deadline = Date().addingTimeInterval(3)
            while Date() < deadline {
                if let frame = try await core.softwareFrame(), frame.revision > (latest?.revision ?? 0) { latest = frame; arrived = Date() }
                if latest != nil, Date().timeIntervalSince(arrived) > 0.3 { break }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            let frame = Frame(try #require(latest, "No frame rendered after seeking to \(seconds)"))
            if let dump = ProcessInfo.processInfo.environment["FLAYER_STYLED_SUBTITLE_FRAMES"], dump.hasPrefix("/") {
                try? latest?.writePNG(to: URL(fileURLWithPath: dump).appendingPathComponent(String(format: "frame-%.2f-%@.png", seconds, UUID().uuidString)))
            }
            return frame
        }

        func selectedExternalSubtitle() async -> MPVTrack? {
            await c.mpv?.playbackSnapshot().tracks.first { $0.kind == "sub" && $0.selected && $0.external }
        }
    }

    @Test(.enabled(if: enabled))
    func assTagsRenderWithTheirPositionsColoursAndAnimations() async throws {
        let f = try await Fixture()
        do {
            try await f.c.open(.init(source: .files([f.movie]), autoplay: false, enginePreference: .mpv))
            try await f.expectProperty("sub-ass-override", "scale")
            f.c.setSubtitleStyle(FlayerSubtitleStyle())
            try await Task.sleep(nanoseconds: 200_000_000)
            try await f.expectProperty("sub-ass-override", "scale")
            try await f.c.addExternalTrack(f.ass, kind: .subtitle)
            try await f.wait { await f.selectedExternalSubtitle()?.externalFilename == f.ass.path }

            let one = try await f.frame(at: 1.0)
            // \pos + \1c: a red block. The glyph exists only in the Fonts folder beside the files.
            let (redX, redY) = Self.box(120, 90, 20)
            #expect(one.fraction(redX, redY, Self.isRed) > 0.8, "red block at (120,90)")
            // \p1 drawing with \an7 and a yellow \1c.
            #expect(one.fraction(540...580, 255...275, Self.isYellow) > 0.8, "yellow drawing")
            // \blur6 turns the hard edges of the same block into a wide soft ramp.
            func midTones(_ x: Int) -> Int {
                let (xs, ys) = Self.box(x, 300, 50)
                return one.count(xs, ys) { $0.r > 40 && $0.r < 215 }
            }
            let sharp = midTones(120), blurred = midTones(260)
            #expect(blurred > 5 * max(sharp, 1), "blurred mid-tones \(blurred) vs sharp \(sharp)")
            // \move(300,460,660,460,0,4000): a quarter of the way at 1 s, three quarters at 3 s.
            let moveEarly = try #require(one.centroidX(0...959, 430...490, Self.isWhite))
            #expect(abs(moveEarly - 390) < 15, "moving block at \(moveEarly), expected about 390")
            let three = try await f.frame(at: 3.0)
            let moveLate = try #require(three.centroidX(0...959, 430...490, Self.isWhite))
            #expect(abs(moveLate - 570) < 15, "moving block at \(moveLate), expected about 570")
            // \fad(2000,0): faint at 0.4 s, full blue by 2.5 s.
            let (fadeX, fadeY) = Self.box(840, 90, 15)
            let faint = try await f.frame(at: 0.4).mean(fadeX, fadeY) { $0.b }
            let full = try await f.frame(at: 2.5).mean(fadeX, fadeY) { $0.b }

            #expect(full > 200 && faint < 0.4 * full, "fade-in blue \(faint) then \(full)")
            // {\k100}{\k200}: the second syllable is still the secondary (green) colour at 0.5 s
            // and switches to the primary (white) colour when its syllable starts at 1 s.
            let (karaokeX, karaokeY) = Self.box(450, 330, 10)
            let before = try await f.frame(at: 0.5), after = try await f.frame(at: 1.5)
            #expect(before.fraction(karaokeX, karaokeY, Self.isGreen) > 0.8, "karaoke syllable before its time")
            #expect(after.fraction(karaokeX, karaokeY, Self.isWhite) > 0.8, "karaoke syllable after its time")

            // The subtitle-including snapshot carries the same libass output; the video-only one does not.
            let withSubtitles = f.folder.appendingPathComponent("with.png"), withoutSubtitles = f.folder.appendingPathComponent("without.png")
            _ = try await f.frame(at: 1.0)
            let saved = try await f.c.captureService.snapshot(.init(destination: withSubtitles, includeSubtitles: true))
            let shot = try #require(Frame(png: saved))
            let scale = Double(shot.width) / 960
            let shotBox = Self.box(Int(120 * scale), Int(90 * scale), Int(15 * scale))
            #expect(shot.fraction(shotBox.0, shotBox.1, Self.isRed) > 0.8, "snapshot \(shot.width)x\(shot.height) includes the red block")
            let bare = try #require(Frame(png: try await f.c.captureService.snapshot(.init(destination: withoutSubtitles, includeSubtitles: false))))
            #expect(bare.fraction(shotBox.0, shotBox.1, Self.isRed) < 0.05, "video-only snapshot has no subtitle")

            // Styled SRT: FFmpeg's subrip decoder keeps <font color>.
            let srt = try f.write("styled.srt", "1\n00:00:00,000 --> 00:00:05,000\n<font color=\"#00ff00\">GREEN</font>\n")
            try await f.c.addExternalTrack(srt, kind: .subtitle)
            try await f.wait { await f.selectedExternalSubtitle()?.externalFilename == srt.path }
            let srtFrame = try await f.frame(at: 1.0)
            #expect(srtFrame.count(0...959, 378...539, Self.isGreen) > 50, "green SRT text")
            // WebVTT: <b> is honoured (cue settings and ::cue CSS are not, an FFmpeg decoder limit).
            func whiteText(_ name: String, _ text: String) async throws -> Int {
                let vtt = try f.write(name, "WEBVTT\n\n00:00:00.000 --> 00:00:05.000\n\(text)\n")
                try await f.c.addExternalTrack(vtt, kind: .subtitle)
                try await f.wait { await f.selectedExternalSubtitle()?.externalFilename == vtt.path }
                return try await f.frame(at: 1.0).count(0...959, 378...539, Self.isWhite)
            }
            let regular = try await whiteText("plain.vtt", "Bold"), bold = try await whiteText("bold.vtt", "<b>Bold</b>")
            #expect(regular > 50 && bold > regular, "bold WebVTT \(bold) vs regular \(regular)")

            // 3D per-eye burn-in uses lavfi `subtitles`. The probe reads the libavfilter libmpv loaded;
            // when that build lacks libass the command says so and composes no unbuildable graph.
            #expect(MPVBackend.lavfiFilterAvailable("scale") == true)
            if MPVBackend.lavfiFilterAvailable("subtitles") == false {
                f.run("101_0_11_3_13_1")
                try await f.wait { f.errors.contains { $0.contains("libass") } }
                f.errors.removeAll { $0.contains("libass") }
                let vf = await f.property("vf"), visibility = await f.property("sub-visibility")
                #expect(!vf.contains("subtitles=") && visibility == "yes", "vf \(vf), sub-visibility \(visibility)")
                f.run("101_0_11_3_13_0")
            }
            #expect(f.errors.isEmpty, "errors: \(f.errors)")
        } catch { await f.close(); throw error }
        await f.close()
    }

    @Test(.enabled(if: enabled))
    func theAnimationSwitchAndTheStyleOverrideComposeOneValue() async throws {
        let f = try await Fixture()
        do {
            try await f.c.open(.init(source: .files([f.movie]), autoplay: false, enginePreference: .mpv))
            try await f.c.addExternalTrack(f.ass, kind: .subtitle)
            try await f.wait { await f.selectedExternalSubtitle() != nil }
            let animations = FlayerCommandID(rawValue: "flayer.menu.101_0_10_19")
            let (redX, redY) = Self.box(120, 90, 20)
            let band = (440...520, 470...539)
            let scaled = try await f.frame(at: 1.0)
            #expect(scaled.fraction(redX, redY, Self.isRed) > 0.8)
            #expect(scaled.count(band.0, band.1, Self.isRed) > 50, "the plain red line")
            #expect(f.runtime.state(of: animations)?.isChecked == true)

            // Animations off: every tag is stripped, so nothing is positioned or coloured at (120,90).
            f.run("101_0_10_19")
            try await f.expectProperty("sub-ass-override", "strip")
            #expect(f.runtime.state(of: animations)?.isChecked == false)
            let stripped = try await f.frame(at: 1.0)
            #expect(stripped.fraction(redX, redY, Self.isRed) < 0.05, "tags stripped")
            f.run("101_0_10_19")
            try await f.expectProperty("sub-ass-override", "scale")
            #expect(f.runtime.state(of: animations)?.isChecked == true)

            // The style override forces the user's style; re-enabling animations keeps "force".
            var style = FlayerSubtitleStyle(); style.overrideASS = true; style.textColorRGBA = 0x00FF00FF
            f.c.setSubtitleStyle(style)
            try await f.expectProperty("sub-ass-override", "force")
            f.run("101_0_10_19")
            try await f.expectProperty("sub-ass-override", "strip")
            f.run("101_0_10_19")
            try await f.expectProperty("sub-ass-override", "force")
            let forced = try await f.frame(at: 1.0)
            #expect(forced.count(band.0, band.1, Self.isGreen) > 30, "the plain line takes the user's green")
            #expect(forced.count(band.0, band.1, Self.isRed) < 10, "and loses its red style")
            let secondary = await f.property("secondary-sub-ass-override")
            #expect(secondary == "strip", "secondary subtitles stay plain by default")

            // Secondary subtitle: plain text unless 副字幕保留 ASS 样式 is on.
            f.c.setSubtitleStyle(FlayerSubtitleStyle())
            try await f.expectProperty("sub-ass-override", "scale")
            let primary = try f.write("primary.srt", "1\n00:00:00,000 --> 00:00:05,000\nPrimary\n")
            try await f.c.addExternalTrack(primary, kind: .subtitle)
            try await f.wait { await f.selectedExternalSubtitle()?.externalFilename == primary.path }
            let loader = try #require(f.runtime.secondarySubtitleLoader)
            try await loader(f.ass)
            try await f.wait { f.c.model.secondarySubtitle != nil }
            let plainSecondary = try await f.frame(at: 1.0)
            #expect(plainSecondary.fraction(redX, redY, Self.isRed) < 0.05, "secondary ASS drawn as plain text")
            let media = try #require(f.runtime.mediaService)
            media.update { $0.secondaryASSStyles = true }
            try await media.applyASSOverride()
            try await f.expectProperty("secondary-sub-ass-override", "scale")
            let styledSecondary = try await f.frame(at: 1.0)
            #expect(styledSecondary.fraction(redX, redY, Self.isRed) > 0.8, "secondary ASS keeps its positioned colour")
            #expect(f.errors.isEmpty, "errors: \(f.errors)")
        } catch { await f.close(); throw error }
        await f.close()
    }

    /// mpv answers sub-add before it notifies the track-list change, so the new track must be
    /// found by asking mpv, not the observed copy: every load becomes the secondary track.
    @Test(.enabled(if: enabled))
    func secondarySubtitlesLoadedBackToBackEachBecomeTheSecondaryTrack() async throws {
        let f = try await Fixture()
        do {
            try await f.c.open(.init(source: .files([f.movie]), autoplay: false, enginePreference: .mpv))
            try await f.c.addExternalTrack(f.ass, kind: .subtitle)
            try await f.wait { await f.selectedExternalSubtitle()?.externalFilename == f.ass.path }
            let primary = await f.property("sid")
            let loader = try #require(f.runtime.secondarySubtitleLoader)
            for index in 0..<40 {
                let url = try f.write("secondary-\(index).srt", "1\n00:00:00,000 --> 00:00:05,000\nSecondary \(index)\n")
                try await loader(url)
                let secondary = await f.property("secondary-sid")
                try await f.wait { await f.c.mpv?.playbackSnapshot().tracks.contains { $0.externalFilename == url.path } == true }
                let added = await f.c.mpv?.playbackSnapshot().tracks.first { $0.kind == "sub" && $0.externalFilename == url.path }
                #expect(added.map { String($0.id) } == secondary, "load \(index): secondary-sid \(secondary), added \(String(describing: added?.id))")
                #expect(await f.property("sid") == primary, "load \(index) keeps the primary subtitle")
            }
            #expect(f.errors.isEmpty, "errors: \(f.errors)")
        } catch { await f.close(); throw error }
        await f.close()
    }

    @Test(.enabled(if: enabled))
    func aSubtitleImportedUnderAVFoundationReopensInMPVWithIt() async throws {
        let f = try await Fixture()
        do {
            try await f.c.open(.init(source: .url(f.movie), autoplay: false, enginePreference: .avfoundation))
            #expect(f.c.model.engine == .avfoundation)
            f.c.seek(.absolute(2))
            try await f.wait { abs(f.c.model.position - 2) < 0.1 }
            try await f.c.addExternalTrack(f.ass, kind: .subtitle)
            #expect(f.c.model.engine == .mpv)
            let track = await f.selectedExternalSubtitle()
            #expect(track?.externalFilename == f.ass.path)
            #expect(abs(f.c.model.position - 2) < 0.25, "the position is kept (\(f.c.model.position))")
            let (redX, redY) = Self.box(120, 90, 20)
            let switched = try await f.frame(at: 2.0)
            #expect(switched.fraction(redX, redY, Self.isRed) > 0.8, "rendered by libass")

            // A video and its subtitle opened together (drop, Finder, /sub=): the subtitle is
            // attached and chooses mpv even when AVFoundation is the default engine.
            f.c.configuration.defaultEngine = .avfoundation
            try await f.c.open(.init(source: .files([f.movie]), autoplay: false), attachingSubtitles: [f.ass])
            #expect(f.c.model.engine == .mpv)
            let attached = await f.selectedExternalSubtitle()
            #expect(attached?.externalFilename == f.ass.path)
            #expect(!f.c.playlist.items.contains { $0.url.pathExtension == "ass" })

            // Through the session: a subtitle on its own attaches to what is playing.
            let session = FlayerSession(controller: f.c)
            let generation = f.c.generation
            let second = try f.write("second.ass", Self.styledASS)
            await session.open(.init(source: .files([second]))).value
            #expect(f.c.generation == generation, "the video is not reopened")
            let added = await f.selectedExternalSubtitle()
            #expect(added?.externalFilename == second.path)
            #expect(session.ui.osd?.text == "已加载字幕：second.ass")
            // A video and its subtitle in one request (one drop, one Finder open): the subtitle is attached, not queued.
            await session.open(.init(source: .files([f.movie, second]), autoplay: false)).value
            #expect(f.c.originalSource?.url.standardizedFileURL == f.movie.standardizedFileURL)
            let together = await f.selectedExternalSubtitle()
            #expect(together?.externalFilename == second.path)
            #expect(!f.c.playlist.items.contains { $0.url.pathExtension == "ass" })
            #expect(f.errors.isEmpty, "errors: \(f.errors)")
        } catch { await f.close(); throw error }
        await f.close()
    }

    @Test(.enabled(if: enabled))
    func aTranslatedStyledSubtitleKeepsItsTagsAndLoadsInMPV() async throws {
        let f = try await Fixture()
        do {
            try await f.c.open(.init(source: .url(f.movie), autoplay: false, enginePreference: .avfoundation))
            let translation = f.c.translationService
            translation.configuration.persistentCacheEnabled = false
            translation.translatorFactory = { _, _, _ in UppercasingTranslator() }
            let id = try translation.startTranslation(source: f.ass, sourceLanguage: "en", targetLanguage: "zh-Hans", engine: .deepLX, mode: .translatedOnly)
            try await f.wait(10) {
                guard let job = f.c.model.translationJobs.first(where: { $0.id == id }) else { return false }
                if case .running = job.state { return false }
                if case .preparing = job.state { return false }
                return true
            }
            let job = try #require(f.c.model.translationJobs.first { $0.id == id })
            guard case .finished(let output) = job.state else { Issue.record("translation ended as \(job.state)"); throw MPVBackendError.timedOut }
            // Drawing and karaoke cues are kept untranslated (and say so); the output itself loads.
            #expect(job.warnings.allSatisfy { $0.hasPrefix("Cue ") }, "\(job.warnings)")
            let text = try String(contentsOf: output, encoding: .utf8)
            for tag in [#"\pos(120,90)\1c&H0000FF&"#, #"\move(300,460,660,460,0,4000)"#, #"{\k100}"#, #"\p1}m 0 0 l 80 0 80 50 0 50{\p0}"#, #"\blur6"#] {
                #expect(text.contains(tag), "translated file keeps \(tag)")
            }
            #expect(f.c.model.engine == .mpv, "the translation loads through the switch to mpv")
            let loaded = await f.selectedExternalSubtitle()
            #expect(loaded?.externalFilename == output.path)
            let (redX, redY) = Self.box(120, 90, 20)
            let frame = try await f.frame(at: 1.0)
            #expect(frame.fraction(redX, redY, Self.isRed) > 0.8, "the translated subtitle renders its styles")
            #expect(f.errors.isEmpty, "errors: \(f.errors)")
        } catch { await f.close(); throw error }
        await f.close()
    }
}
