import Foundation
import Testing
@testable import Flayer

@Suite("Catalog area commands")
struct CommandCatalogAreaTests {
    @Test func stereoHintsFromFileNames() {
        #expect(FlayerVideoCommandService.stereoHint(fileName: "Movie.2019.3D.HSBS.1080p.mkv")?.input == .sbs)
        #expect(FlayerVideoCommandService.stereoHint(fileName: "Movie 3D Full-SBS.mkv")?.full == true)
        #expect(FlayerVideoCommandService.stereoHint(fileName: "clip_H-OU_.mp4")?.input == .tab)
        #expect(FlayerVideoCommandService.stereoHint(fileName: "Movie.TAB.mkv")?.full == false)
        #expect(FlayerVideoCommandService.stereoHint(fileName: "Subway.Surfers.mkv") == nil)
    }

    @Test func stereoFragments() {
        #expect(FlayerVideoCommandService.stereoFragment(input: .sbs, full: false, swap: false, outputIndex: 9, rightOffset: [0, 0]) == "stereo3d=sbs2l:arcd")
        #expect(FlayerVideoCommandService.stereoFragment(input: .tab, full: true, swap: true, outputIndex: 2, rightOffset: [0, 0]) == "stereo3d=abr:ml")
        #expect(FlayerVideoCommandService.stereoFragment(input: .sbs, full: false, swap: false, outputIndex: 0, rightOffset: [0, 0]) == nil)
        let shifted = FlayerVideoCommandService.stereoFragment(input: .sbs, full: false, swap: false, outputIndex: 9, rightOffset: [4, -2]) ?? ""
        #expect(shifted.hasPrefix("split[fs_a][fs_b]") && shifted.contains("pad=iw+8:ih+8:8:2") && shifted.hasSuffix("stereo3d=sbs2l:arcd"))
        #expect(FlayerVideoCommandService.stereoFragment(input: .flat, full: false, swap: false, outputIndex: 9, rightOffset: [0, 0]) == nil)
    }

    @Test func stereoSubtitlesEscapeFilenameAndFontsDirectoryForBothEyes() throws {
        let fragment = try #require(FlayerVideoCommandService.subtitleStereoFragment(
            mode: .sbs, path: #"/videos/Director's: Cut, [HD]\track.ass"#, streamIndex: 2,
            width: 1920, height: 1080, scaleAfter: true, depth: 0, lift: 0,
            fontsDirectory: #"/videos/Editor'\#u{0301}s: Notes, [HD]\Fonts"#
        ))
        let options = #"subtitles=filename=/videos/Director\\\'s\\: Cut\, \[HD\]\\\\track.ass:si=2:original_size=1920x1080"#
            + #":fontsdir=/videos/Editor\\\'\#u{0301}s\\: Notes\, \[HD\]\\\\Fonts:force_style="#
        #expect(fragment.components(separatedBy: options).count == 3)
    }

    @Test func imageAndResizeFragments() {
        #expect(FlayerVideoCommandService.imageFragment(["deblock", "soften"], fps: 24) == "gblur=sigma=0.8,deblock=filter=weak:block=8")
        #expect(FlayerVideoCommandService.imageFragment(["frameDouble"], fps: 23.976) == "framerate=fps=47.952")
        #expect(FlayerVideoCommandService.imageFragment(["frameDouble"], fps: nil) == nil)
        #expect(FlayerVideoCommandService.resizeFragment(.below, width: 1280, height: 720, target: [1920, 1080]) != nil)
        #expect(FlayerVideoCommandService.resizeFragment(.below, width: 3840, height: 2160, target: [1920, 1080]) == nil)
        #expect(FlayerVideoCommandService.resizeFragment(.above, width: 3840, height: 2160, target: [1920, 1080]) != nil)
        #expect(FlayerVideoCommandService.resizeFragment(.none, width: 3840, height: 2160, target: [1920, 1080]) == nil)
    }

    @Test func marginComposition() {
        var p = FlayerVideoCommandService.Preferences()
        p.bottomMarginPercent = 10; p.bottomMarginOnlyWithSubtitles = true
        #expect(FlayerVideoCommandService.margins(p, hasSubtitles: false, fullscreen: false, frontend: 0).bottom == 0)
        #expect(abs(FlayerVideoCommandService.margins(p, hasSubtitles: true, fullscreen: false, frontend: 0).bottom - 0.1) < 1e-9)
        #expect(abs(FlayerVideoCommandService.margins(p, hasSubtitles: true, fullscreen: true, frontend: 0.14).bottom - 0.14) < 1e-9)
        p.screenMargins = [0.02, 0, 0.03, 0]; p.screenMarginsFullscreenOnly = true
        #expect(FlayerVideoCommandService.margins(p, hasSubtitles: true, fullscreen: false, frontend: 0).top == 0)
        #expect(abs(FlayerVideoCommandService.margins(p, hasSubtitles: true, fullscreen: true, frontend: 0).bottom - 0.13) < 1e-9)
        p.reserveSubtitleLines = 4
        #expect(FlayerVideoCommandService.margins(p, hasSubtitles: true, fullscreen: false, frontend: 0).alignBottom)
    }

    @Test func subtitleSpeedAndAudioEffects() {
        #expect(FlayerMediaCommandService.subtitleSpeed(videoFPS: 23.976, target: 25).map { abs($0 - 0.95904) < 1e-5 } == true)
        #expect(FlayerMediaCommandService.subtitleSpeed(videoFPS: nil, target: 25) == nil)
        #expect(FlayerMediaCommandService.audioFXFragment(["voice", "crystalizer"]) == "crystalizer=i=2,volume=-3.5dB,equalizer=f=150:t=o:w=1.5:g=-2,equalizer=f=1000:t=o:w=1:g=1.5,"
            + "equalizer=f=2800:t=o:w=1:g=3,acompressor=threshold=0.1:ratio=1.8:attack=15:release=200:knee=4:makeup=1.2")
        #expect(FlayerMediaCommandService.audioFXFragment([]) == nil)
    }

    /// Pins the exact libavfilter spelling of every effect fragment (checked against ffmpeg 9.0.2: the filter is `crystalizer`,
    /// there is no `acrystalizer`; its intensity option is `i`).
    @Test func audioEffectFragmentsUseRealFilterNames() {
        #expect(FlayerMediaCommandService.audioFXFragment(["crystalizer"]) == "crystalizer=i=2")
        #expect(FlayerMediaCommandService.audioFXFragment(["denoise"]) == "afftdn=nr=12:nf=-40")
        #expect(FlayerMediaCommandService.audioFXFragment(["reverb"]) == "aecho=0.8:0.85:40|70:0.25|0.18")
        #expect(FlayerMediaCommandService.audioFXFragment(["voice"]) == "volume=-3.5dB,equalizer=f=150:t=o:w=1.5:g=-2,equalizer=f=1000:t=o:w=1:g=1.5,"
            + "equalizer=f=2800:t=o:w=1:g=3,acompressor=threshold=0.1:ratio=1.8:attack=15:release=200:knee=4:makeup=1.2")
        #expect(FlayerMediaCommandService.audioFXFragment(["voice", "reverb", "denoise", "crystalizer"])
                == "crystalizer=i=2,afftdn=nr=12:nf=-40,aecho=0.8:0.85:40|70:0.25|0.18,volume=-3.5dB,equalizer=f=150:t=o:w=1.5:g=-2,equalizer=f=1000:t=o:w=1:g=1.5,"
                + "equalizer=f=2800:t=o:w=1:g=3,acompressor=threshold=0.1:ratio=1.8:attack=15:release=200:knee=4:makeup=1.2")
        #expect(FlayerMediaCommandService.audioFXFragment(["crystalizer"])?.contains("acrystalizer") == false)
    }

    @Test func labelledGraphsUseLengthQuoting() {
        #expect(PlaybackCoordinator.composeFilters("lavfi=[hflip]", extra: ["40": "gblur"]) == "lavfi=[hflip,gblur]")
        let graph = PlaybackCoordinator.composeFilters("", extra: ["90": "split[a][b];[a][b]hstack"])
        #expect(graph == "lavfi=%24%split[a][b];[a][b]hstack")
        #expect(PlaybackCoordinator.composeFilters("", extra: [:]) == "")
    }

    @Test func videoPreferencesDecodeOlderData() throws {
        let decoded = try JSONDecoder().decode(FlayerVideoCommandService.Preferences.self, from: Data(#"{"stereoOutput":3,"bottomMarginPercent":15}"#.utf8))
        #expect(decoded.stereoOutput == 3 && decoded.bottomMarginPercent == 15 && decoded.keepAspect && !decoded.subtitlesAtBottom)
    }

    @Test func everyAreaLeafIsMappedOrExplained() throws {
        let catalog = try CommandCatalog()
        let areaPrefixes = ["101_0_6_", "101_0_10_", "101_0_11_1", "101_0_11_2", "101_0_11_3", "101_0_11_4", "101_0_11_6", "101_0_11_8",
                            "101_0_11_9", "101_0_11_10", "101_0_11_11", "101_0_12_", "101_0_17_", "101_0_18_", "106_"]
        let systemOwned = ["101_0_11_12_", "101_0_11_13_", "101_0_11_14_", "101_0_12_19_"]
        let planned = catalog.records.filter { record in
            guard let key = record.sourceKey, areaPrefixes.contains(where: key.hasPrefix), !systemOwned.contains(where: key.hasPrefix) else { return false }
            if case .planned = record.entry.availability { return true }
            return false
        }
        #expect(planned.isEmpty, "unmapped: \(planned.map(\.sourceKey))")
    }
}

@Suite("System area commands")
@MainActor
struct CommandCatalogSystemTests {
    @Test func similarFileStems() {
        #expect(PlaybackCoordinator.similarityStem("Show.S01E03.[1080p]") == PlaybackCoordinator.similarityStem("Show.S01E04.[720p]"))
        #expect(PlaybackCoordinator.similarityStem("[字幕组] 某番 - 01 [1080P]") == PlaybackCoordinator.similarityStem("[字幕组] 某番 - 12 [1080P]"))
        #expect(PlaybackCoordinator.similarityStem("Movie A") != PlaybackCoordinator.similarityStem("Other Film"))
    }

    @Test func similarFilesAndRelatedSubtitles() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-similar-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in ["Show E01.mkv", "Show E02.mkv", "Show E10.mkv", "Trailer.mp4", "Show E01.zh.srt", "Show E01.ass", "notes.txt", "list.m3u"] {
            FileManager.default.createFile(atPath: folder.appendingPathComponent(name).path, contents: Data())
        }
        let first = folder.appendingPathComponent("Show E01.mkv")
        #expect(PlaybackCoordinator.similarFiles(to: first, policy: .similar)?.map(\.lastPathComponent) == ["Show E01.mkv", "Show E02.mkv", "Show E10.mkv"])
        #expect(PlaybackCoordinator.similarFiles(to: first, policy: .all)?.count == 4)
        #expect(PlaybackCoordinator.similarFiles(to: first, policy: .selected) == [first])
        #expect(Set(FlayerSystemCommandService.relatedSubtitles(of: first).map(\.lastPathComponent)) == ["Show E01.zh.srt", "Show E01.ass"])
    }

    @Test func playbackFinishedHonoursQueueThenFinishActions() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-finish-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let suite = "flayer.system.tests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        let system = FlayerSystemCommandService(coordinator: c, defaults: defaults)
        var exits = 0
        system.terminate = { exits += 1 }
        let a = MediaSource(url: folder.appendingPathComponent("a.mkv")), b = MediaSource(url: folder.appendingPathComponent("b.mkv"))
        c.playlist.load(sources: [a, b])
        system.enqueue([b.id])
        #expect(system.playbackFinished(queueFinished: false))
        #expect(system.queue.isEmpty && c.playlist.currentItem?.id == b.id)
        system.update { $0.finishAction = .exitAfterAll }
        #expect(!system.playbackFinished(queueFinished: false))
        #expect(system.playbackFinished(queueFinished: true) && exits == 1)
        system.update { $0.finishAction = .none; $0.closeAtEnd = true }
        #expect(system.playbackFinished(queueFinished: true))
        #expect(!system.playbackFinished(queueFinished: false))
        // The coordinator's hook routes through the service.
        #expect(c.onPlaybackFinished?(true) == true)
    }

    @Test func systemPreferencesDecodeOlderData() throws {
        let prefs = try JSONDecoder().decode(FlayerSystemCommandService.Preferences.self, from: Data(#"{"closeAtEnd":true}"#.utf8))
        #expect(prefs.closeAtEnd && prefs.preventScreensaver && prefs.similarFiles == .similar)
    }

    @Test func catalogHasNoPlannedLeftovers() throws {
        let catalog = try CommandCatalog()
        let planned = catalog.records.filter { if case .planned = $0.entry.availability { return true }; return false }
        #expect(planned.isEmpty, "planned: \(planned.map(\.id))")
        let unexplained = catalog.records.filter { record in
            if case .notApplicable(let alternative) = record.entry.availability { return (alternative ?? "").count < 10 }
            return false
        }
        #expect(unexplained.isEmpty, "notApplicable without reason: \(unexplained.map(\.id))")
    }
}

@Suite("Live resolve retry policy")
struct LiveRetryPolicyTests {
    @Test func onlyTransientFailuresRetry() {
        #expect(PlaybackCoordinator.isTransientLiveFailure(URLError(.timedOut)))
        #expect(PlaybackCoordinator.isTransientLiveFailure(FlayerError(category: .network, message: "x")))
        #expect(!PlaybackCoordinator.isTransientLiveFailure(FlayerError(category: .liveOffline, message: "x")))
        #expect(!PlaybackCoordinator.isTransientLiveFailure(FlayerError(category: .liveLoginRequired, message: "x")))
        #expect(!PlaybackCoordinator.isTransientLiveFailure(CancellationError()))
    }
}
