import AppKit
import Combine
import Foundation
import Testing
@testable import Flayer

/// T1 B/C: complete parameter sets, not just successful dispatch. Credentials,
/// user media and system output-device controls are deliberately not involved.
@Suite("Native subtitle and audio catalog acceptance", .serialized)
@MainActor struct CommandCatalogMediaNativeTests {
    private nonisolated static let enabled = ProcessInfo.processInfo.environment["FLAYER_NATIVE_COMMAND_ACCEPTANCE"] == "1"

    @Test(.enabled(if: enabled))
    func subtitleOffsetsMarginsPlacementAndPersistenceReachNativeState() async throws {
        let f = try await Fixture.make()
        do {
            let offsets = [("101_0_10_9_12", "MarginL=10,MarginR=30"), ("101_0_10_9_13", "")]
            for (key, expected) in offsets {
                try f.run(key)
                try await f.wait { try await f.string("sub-ass-style-overrides") == expected }
            }
            let margins = [("101_0_10_9_15", "sub-margin-x", 5.0), ("101_0_10_9_16", "sub-margin-x", -5.0),
                           ("101_0_10_9_17", "sub-margin-y", 5.0), ("101_0_10_9_18", "sub-margin-y", -5.0)]
            for (key, property, delta) in margins {
                let previous = try await f.number(property)
                try f.run(key)
                try await f.wait { abs(try await f.number(property) - previous - delta) < 0.001 }
            }
            for (key, property) in [("101_0_10_16", "stretch-image-subs-to-screen"),
                                    ("101_0_10_17", "sub-use-margins"), ("101_0_10_18", "sub-ass-force-margins")] {
                let original = try await f.string(property)
                try f.run(key)
                try await f.wait { try await f.string(property) != original }
                try await f.wait { f.checked(key) }
                #expect(f.checked(key))
                if key == "101_0_10_18" { #expect(try await f.number("sub-pos") == 100) }
                try f.run(key)
                try await f.wait { try await f.string(property) == original }
                try await f.wait { !f.checked(key) }
                #expect(!f.checked(key))
            }
            let keep = "101_0_10_10_4"
            try f.run(keep)
            #expect(f.media.preferences.keepSubtitleSync && f.checked(keep))
            let stored = FlayerMediaCommandService(coordinator: f.c, defaults: f.defaults)
            #expect(stored.preferences.keepSubtitleSync)
            f.c.setSubtitleDelay(0.75)
            try await f.wait { abs(f.c.model.subtitleDelay - 0.75) < 0.001 }
            try await f.c.open(.init(source: .url(f.movie), autoplay: false, enginePreference: .mpv))
            #expect(abs(try await f.number("sub-delay") - 0.75) < 0.001)
            try f.run(keep)
            #expect(!f.media.preferences.keepSubtitleSync && !f.checked(keep))
            try await f.c.open(.init(source: .url(f.movie), autoplay: false, enginePreference: .mpv))
            #expect(abs(try await f.number("sub-delay")) < 0.001)
            #expect(!FlayerMediaCommandService(coordinator: f.c, defaults: f.defaults).preferences.keepSubtitleSync)
            try await f.finish()
        } catch { await f.close(); throw error }
    }

    @Test(.enabled(if: enabled))
    func subtitleSaveModesBakeActualSyncAndTranslationToggleControlsFiles() async throws {
        let f = try await Fixture.make()
        do {
            let original = try Data(contentsOf: f.movie)
            let translated = f.folder.appendingPathComponent("generated translation.srt")
            let translatedBytes = Data("1\n00:00:01,000 --> 00:00:03,000\nSynthetic translated cue\n".utf8)
            try translatedBytes.write(to: translated)
            f.c.model.translationJobs = [.init(sourceName: "synthetic", engine: .apple, targetLanguage: "ja", mode: .translatedOnly,
                                               state: .finished(outputURL: translated))]
            let saveTranslation = "101_0_10_11_4"
            #expect(f.checked(saveTranslation))
            try f.run(saveTranslation)
            #expect(!f.media.preferences.saveTranslation && !f.checked(saveTranslation))
            let asOutput = f.folder.appendingPathComponent("save as.srt")
            f.runtime.inputHandler = { request in
                #expect(request.purpose == .saveSubtitle)
                return .destination(asOutput, allowOverwrite: false)
            }
            try f.run("101_0_10_11_2")
            try await f.wait { FileManager.default.fileExists(atPath: asOutput.path) && !f.c.subtitleEditing.isExporting }
            let unadjusted = try SubtitleParser.parse(url: asOutput)
            #expect(unadjusted.cues.count == 2 && abs(unadjusted.cues[0].start - 1) < 0.001)
            #expect(!FileManager.default.fileExists(atPath: f.folder.appendingPathComponent("save as.ja.srt").path))
            try f.run(saveTranslation)
            #expect(f.media.preferences.saveTranslation && f.checked(saveTranslation))
            let named = f.movie.deletingPathExtension().appendingPathExtension("srt")
            try f.run("101_0_10_11_1")
            try await f.wait { FileManager.default.fileExists(atPath: named.path) && !f.c.subtitleEditing.isExporting }
            #expect(try SubtitleParser.parse(url: named).cues[0].start == unadjusted.cues[0].start)
            #expect(try Data(contentsOf: named.deletingPathExtension().appendingPathExtension("ja.srt")) == translatedBytes)
            try await f.core.setProperty("sub-speed", double: 1.25)
            f.c.setSubtitleDelay(0.75)
            try await f.wait { abs(f.c.model.subtitleDelay - 0.75) < 0.001 }
            let applied = try #require(await f.media.suggestedSubtitleURL(nextToVideo: false))
            try f.run("101_0_10_11_0")
            try await f.wait { FileManager.default.fileExists(atPath: applied.path) && !f.c.subtitleEditing.isExporting }
            let adjusted = try SubtitleParser.parse(url: applied)
            #expect(abs(adjusted.cues[0].start - 2) < 0.001 && abs(adjusted.cues[0].end - 4.5) < 0.001)
            try await f.wait {
                let delay = try await f.number("sub-delay"), speed = try await f.number("sub-speed")
                return abs(delay) < 0.001 && abs(speed - 1) < 0.001
            }
            let tracks = await f.core.playbackSnapshot()
            #expect(tracks.tracks.contains { $0.kind == "sub" && $0.selected && $0.externalFilename == applied.path })
            #expect(try Data(contentsOf: f.movie) == original)
            #expect(FlayerMediaCommandService(coordinator: f.c, defaults: f.defaults).preferences.saveTranslation)
            try await f.finish()
        } catch { await f.close(); throw error }
    }

    @Test(.enabled(if: enabled))
    func copyCurrentSubtitlePreservesClipboardAndRendererReportsActualTarget() async throws {
        let f = try await Fixture.make()
        let clipboard = NSPasteboard.general
        let saved = clipboard.pasteboardItems?.map { item in item.types.compactMap { type in item.data(forType: type).map { (type, $0) } } } ?? []
        defer {
            clipboard.clearContents()
            let restored = saved.map { values -> NSPasteboardItem in
                let item = NSPasteboardItem(); for (type, bytes) in values { item.setData(bytes, forType: type) }; return item
            }
            clipboard.writeObjects(restored)
        }
        do {
            try await f.core.seek(to: 1.5)
            try await f.wait { (try await f.core.propertyString("sub-text"))?.contains("Synthetic catalog cue") == true }
            let expected = try await f.string("sub-text")
            try f.run("101_0_10_15")
            try await f.wait { clipboard.string(forType: .string) == expected }
            var settings: [FlayerSettingsPane] = []
            f.runtime.interactionHandler = { interaction in
                if case .settings(let pane) = interaction { settings.append(pane); return true }; return false
            }
            try f.run("101_0_10_8")
            #expect(settings == [.subtitles])
            // This checks the concrete handler target only; T2 still must open
            // and inspect the actual packaged settings window.
            try await f.finish()
        } catch { await f.close(); throw error }
    }

    @Test(.enabled(if: enabled))
    func subtitleSaveChooserCannotReplaceOutputAfterMediaChanges() async throws {
        let f = try await Fixture.make()
        do {
            let destination = f.folder.appendingPathComponent("Existing synthetic subtitle.srt")
            let marker = Data("Original synthetic destination; never overwrite after a stale chooser".utf8)
            try marker.write(to: destination)
            var chooser: CheckedContinuation<CommandInputValue?, Never>?
            var requested = false, returned = false
            f.runtime.inputHandler = { request in
                #expect(request.purpose == .saveSubtitle)
                requested = true
                let value = await withCheckedContinuation { chooser = $0 }
                returned = true
                return value
            }
            try f.run("101_0_10_11_2")
            try await f.wait { requested }
            try await f.c.open(.init(source: .url(f.movie), autoplay: false, enginePreference: .mpv))
            let continuation = try #require(chooser)
            continuation.resume(returning: .destination(destination, allowOverwrite: true))
            try await f.wait { returned }
            // A bounded silence interval proves the stale callback does not
            // schedule a native/file job after returning from the chooser.
            for _ in 0..<50 { try await Task.sleep(nanoseconds: 10_000_000) }
            #expect(try Data(contentsOf: destination) == marker)
            #expect(!f.c.subtitleEditing.isExporting)
            #expect(!f.c.model.tracks.contains { $0.isExternal && $0.title == destination.lastPathComponent })
            try await f.finish()
        } catch { await f.close(); throw error }
    }

    @Test(.enabled(if: enabled))
    func subtitleOverwriteValidatesBeforeReplacingExistingTargets() async throws {
        for scenario in 0..<5 {
            let f = try await Fixture.make(softwareRendering: true, visible: false)
            do {
                let ext = scenario == 0 ? "mkv" : scenario >= 2 && scenario <= 3 ? "ass" : "srt"
                let target = f.folder.appendingPathComponent("Existing synthetic target." + ext)
                let original = Data("Synthetic existing target must survive rejected or cancelled conversion".utf8)
                try original.write(to: target)
                var rejections: [FlayerError] = []
                f.runtime.errorHandler = { rejections.append($0) }
                f.runtime.inputHandler = { _ in .destination(target, allowOverwrite: true) }
                var observer: AnyCancellable?
                var replacementBytes: Data?
                if scenario == 1 {
                    let source = f.folder.appendingPathComponent("Legacy UTF16.srt")
                    let text = "\u{FEFF}1\r\n00:00:01,000 --> 00:00:03,000\r\nSynthetic legacy cue\r\n"
                    try #require(text.data(using: .utf16LittleEndian)).write(to: source)
                    try await f.core.setProperty("sub-codepage", string: "utf-16le")
                    try await f.c.addExternalTrack(source, kind: .subtitle)
                    try await f.wait { f.c.model.tracks.contains { $0.isExternal && f.c.model.selectedTracks[.subtitle] == $0.id } }
                } else if scenario == 2 || scenario == 3 {
                    let source = f.folder.appendingPathComponent("Large synthetic source.ass")
                    let header = "[Script Info]\nScriptType: v4.00+\n[V4+ Styles]\nFormat: Name,Fontname,Fontsize,PrimaryColour,SecondaryColour,OutlineColour,BackColour,Bold,Italic,Underline,StrikeOut,ScaleX,ScaleY,Spacing,Angle,BorderStyle,Outline,Shadow,Alignment,MarginL,MarginR,MarginV,Encoding\nStyle: Default,Arial,20,&H00FFFFFF,&H00FFFFFF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,1,0,2,10,10,10,1\n[Events]\nFormat: Layer,Start,End,Style,Name,MarginL,MarginR,MarginV,Effect,Text\n"
                    try (header + String(repeating: "Dialogue: 0,0:00:01.00,0:00:03.00,Default,,0,0,0,,Synthetic long cue\n", count: 40000)).write(to: source, atomically: true, encoding: .utf8)
                    try await f.c.addExternalTrack(source, kind: .subtitle)
                    try await f.wait { f.c.model.tracks.contains { $0.isExternal && f.c.model.selectedTracks[.subtitle] == $0.id } }
                    observer = f.c.subtitleEditing.$state.sink { state in
                        if state == .converting {
                            if scenario == 2 {
                                // Published emits in willSet. Cancel on the
                                // next actor turn after that state is stored.
                                Task { @MainActor in await Task.yield(); f.c.subtitleEditing.cancel() }
                            }
                            else {
                                let changed = Data("A concurrent writer replaced the confirmed target".utf8)
                                do { try FileManager.default.removeItem(at: target); try changed.write(to: target, options: .atomic); replacementBytes = changed }
                                catch { Issue.record("Could not arrange the synthetic concurrent target replacement") }
                            }
                        }
                    }
                }
                try f.run("101_0_10_11_2")
                if scenario == 2 {
                    try await f.wait { if case .cancelled = f.c.subtitleEditing.state { return !f.c.subtitleEditing.isExporting }; return false }
                    #expect(rejections.isEmpty)
                } else if scenario == 4 {
                    try await f.wait { f.c.subtitleEditing.state == .saved(target) }
                    #expect(rejections.isEmpty)
                } else {
                    try await f.wait { !rejections.isEmpty }
                    #expect(rejections.count == 1 && rejections[0].category == .unsupportedFormat)
                }
                observer?.cancel()
                let actual = try? Data(contentsOf: target)
                if scenario == 4 {
                    let parsed = try SubtitleParser.parse(url: target)
                    #expect(parsed.cues.count == 2 && abs(parsed.cues[0].start - 1) < 0.001)
                    #expect(actual != original)
                    #expect((try FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions] as? NSNumber)?.intValue == 0o600)
                    #expect(f.c.subtitleEditing.lastPublishedURL == target)
                } else {
                    #expect(actual == (replacementBytes ?? original))
                    #expect(f.c.subtitleEditing.lastPublishedURL == nil)
                }
                #expect(try !FileManager.default.contentsOfDirectory(atPath: f.folder.path).contains { $0.hasPrefix(".Flayer-SubtitleReplace-") })
                try await f.finish()
            } catch { await f.close(); throw error }
        }
    }

    @Test(.enabled(if: enabled))
    func channelAndEffectParametersReachNativeGraphsAndTogglesRestore() async throws {
        let f = try await Fixture.make()
        do {
            for (key, fragment) in [("101_0_12_0_2", "aformat=channel_layouts=stereo"),
                                    ("101_0_12_0_3", "pan=stereo|c0=c0|c1=c0"),
                                    ("101_0_12_0_4", "pan=stereo|c0=c1|c1=c1")] {
                try f.run(key)
                try await f.wait { try await f.string("af").contains(fragment) }
                #expect(try await f.string("audio-channels") == "stereo")
                try await f.wait { f.checked(key) }
                #expect(f.checked(key))
                for other in ["101_0_12_0_2", "101_0_12_0_3", "101_0_12_0_4"] { #expect(f.checked(other) == (other == key)) }
                if key != "101_0_12_0_2" {
                    try f.run(key)
                    try await f.wait { try await !f.string("af").contains("pan=stereo") }
                    try await f.wait { !f.checked(key) }
                    #expect(!f.checked(key))
                }
            }
            for (key, fragment) in [("101_0_12_18_1", "crystalizer"), ("101_0_12_18_2", "afftdn"),
                                    ("101_0_12_18_3", "aecho"), ("101_0_12_18_5", "equalizer=f=2800")] {
                try f.run(key)
                try await f.wait { try await f.string("af").contains(fragment) }
                #expect(f.checked(key))
                try f.run(key)
                try await f.wait { try await !f.string("af").contains(fragment) }
                #expect(!f.checked(key))
            }
            try f.run("101_0_12_18_4")
            try await f.wait { try await f.string("af").contains("0.5*c0-0.5*c1") }
            try await f.wait { f.checked("101_0_12_18_4") }
            #expect(f.checked("101_0_12_18_4"))
            try f.run("101_0_12_18_4")
            try await f.wait { try await !f.string("af").contains("0.5*c0-0.5*c1") }
            try await f.wait { !f.checked("101_0_12_18_4") }
            #expect(!f.checked("101_0_12_18_4"))
            try f.run("101_0_12_18_6")
            try await f.wait { try await f.string("af").contains("pan=stereo|c0=c1|c1=c0") }
            try await f.wait { f.checked("101_0_12_18_6") }
            #expect(f.checked("101_0_12_18_6"))
            try f.run("101_0_12_18_6")
            try await f.wait { try await !f.string("af").contains("pan=stereo") }
            try await f.wait { !f.checked("101_0_12_18_6") }
            #expect(!f.checked("101_0_12_18_6"))
            try await f.finish()
        } catch { await f.close(); throw error }
    }

    @Test(.enabled(if: enabled))
    func appVolumeSyncPoliciesAndVolumeModeRoundTrip() async throws {
        let f = try await Fixture.make()
        do {
            f.c.setVolume(0.5)
            try await f.wait { abs(try await f.number("volume") - 50) < 0.001 }
            for (key, expected) in [("101_0_12_9_4",55.0),("101_0_12_9_5",50.0)] {
                try f.run(key); try await f.wait { abs(try await f.number("volume") - expected) < 0.001 }
                try await f.wait { abs(f.c.model.volume * 100 - expected) < 0.001 }
            }
            try f.run("101_0_12_9_6")
            try await f.wait { try await f.string("mute") == "yes" }
            try await f.wait { f.c.model.isMuted }
            #expect(f.checked("101_0_12_9_6"))
            try f.run("101_0_12_9_6")
            try await f.wait { try await f.string("mute") == "no" }
            try await f.wait { !f.c.model.isMuted }
            #expect(!f.checked("101_0_12_9_6"))
            let sync = [("101_0_12_17_5", "perFile"),("101_0_12_17_6","runtime"),("101_0_12_17_7","always")]
            for (key, policy) in sync {
                f.c.setAudioDelay(0.375)
                try await f.wait { abs(f.c.model.audioDelay - 0.375) < 0.001 }
                try f.run(key)
                for (other, _) in sync { #expect(f.checked(other) == (key == other)) }
                #expect(f.media.preferences.audioSyncPolicy.rawValue == policy)
                try await f.c.open(.init(source: .url(f.movie), autoplay: false, enginePreference: .mpv))
                let expected = policy == "perFile" ? 0.0 : 0.375
                #expect(abs(try await f.number("audio-delay") - expected) < 0.001)
                let reopened = FlayerMediaCommandService(coordinator: f.c, defaults: f.defaults)
                #expect(reopened.preferences.audioSyncPolicy.rawValue == policy)
                #expect(abs(reopened.preferences.savedAudioDelay - (policy == "always" ? 0.375 : 0)) < 0.001)
            }
            for (key, master) in [("101_0_12_8_2", true),("101_0_12_8_0", false)] {
                try f.run(key)
                #expect(f.media.preferences.controlsSystemVolume == master)
                #expect(f.checked("101_0_12_8_2") == master && f.checked("101_0_12_8_0") != master)
                #expect(FlayerMediaCommandService(coordinator: f.c, defaults: f.defaults).preferences.controlsSystemVolume == master)
            }
            // No system-volume command is executed here.
            try await f.finish()
        } catch { await f.close(); throw error }
    }

    @Test(.enabled(if: enabled))
    func allBuiltInEqualizersAndCustomPresetEditingReachNativeFilters() async throws {
        let f = try await Fixture.make()
        do {
            let names = ["flat", "rock", "pop", "classical", "jazz", "vocal"]
            let frequencies = [31.25,62.5,125,250,500,1000,2000,4000,8000,16000]
            func filtersMatch(_ af: String, _ gains: [Double]) -> Bool {
                guard af.components(separatedBy: "equalizer=").count - 1 == gains.filter({ $0 != 0 }).count else { return false }
                for (frequency, gain) in zip(frequencies, gains) where gain != 0 {
                    guard af.contains("equalizer=f=\(frequency):t=q:w=1:g=\(gain)") else { return false }
                }
                return true
            }
            for name in names {
                try f.run("101_0_12_15")
                let expected = AudioEqualizerPresets.bands(for: name).map(Double.init)
                try await f.wait {
                    guard f.c.currentAudioSettings.equalizerEnabled,
                          f.c.currentAudioSettings.equalizerGains == expected,
                          !f.c.hasPendingLegacyAdjustments else { return false }
                    return filtersMatch(try await f.string("af"), expected)
                }
                let af = try await f.string("af")
                #expect(af.components(separatedBy: "equalizer=").count - 1 == expected.filter { $0 != 0 }.count)
                for (frequency, gain) in zip(frequencies, expected) where gain != 0 {
                    #expect(af.contains("equalizer=f=\(frequency):t=q:w=1:g=\(gain)"))
                }
                #expect(f.media.preferences.activeEqualizer == name)
            }
            f.runtime.inputHandler = { request in
                #expect(request.purpose == .equalizerPresetName)
                return .text("Temporary acceptance EQ")
            }
            let originalGains = f.c.currentAudioSettings.equalizerGains
            try f.run("106_0_0")
            try await f.wait { f.media.preferences.customEqualizers["Temporary acceptance EQ"] == originalGains }
            #expect(FlayerMediaCommandService(coordinator: f.c, defaults: f.defaults).preferences.customEqualizers["Temporary acceptance EQ"] == originalGains)
            var edited = f.c.currentAudioSettings
            edited.equalizerGains = Array(repeating: 2, count: 10)
            f.c.setAudioSettings(edited)
            try await f.wait {
                guard f.c.currentAudioSettings.equalizerGains == edited.equalizerGains,
                      !f.c.hasPendingLegacyAdjustments else { return false }
                return filtersMatch(try await f.string("af"), edited.equalizerGains)
            }
            try f.run("106_0_1")
            #expect(f.media.preferences.customEqualizers["Temporary acceptance EQ"] == edited.equalizerGains)
            try f.run("106_0_2")
            #expect(f.media.preferences.customEqualizers["Temporary acceptance EQ"] == nil && f.media.preferences.activeEqualizer == nil)
            #expect(!f.runtime.state(of: .init(rawValue: "flayer.menu.106_0_2"))!.isEnabled)
            try f.run("106_0_4")
            try await f.wait {
                let zero = Array(repeating: 0.0, count: 10)
                guard f.c.currentAudioSettings.equalizerGains == zero,
                      !f.c.hasPendingLegacyAdjustments else { return false }
                return filtersMatch(try await f.string("af"), zero)
            }
            #expect(f.media.preferences.activeEqualizer == "flat")
            let resetAF = try await f.string("af")
            #expect(!resetAF.contains("equalizer="))
            try await f.finish()
        } catch { await f.close(); throw error }
    }

    @MainActor private final class Fixture {
        let folder: URL, movie: URL, suite: String, defaults: UserDefaults
        let c: PlaybackCoordinator, runtime: CommandCatalogRuntime, core: MPVBackend
        let media: FlayerMediaCommandService, window: NSWindow
        var errors: [String] = []
        var lastCommand = "none"
        var listener: Task<Void, Never>?
        init(folder: URL, movie: URL, suite: String, defaults: UserDefaults, c: PlaybackCoordinator,
             runtime: CommandCatalogRuntime, core: MPVBackend, media: FlayerMediaCommandService, window: NSWindow) {
            self.folder = folder; self.movie = movie; self.suite = suite; self.defaults = defaults
            self.c = c; self.runtime = runtime; self.core = core; self.media = media; self.window = window
        }
        static func make(softwareRendering: Bool = false, visible: Bool = true) async throws -> Fixture {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-media-acceptance-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let suite = "flayer.area.acceptance.media." + UUID().uuidString
            let defaults = try #require(UserDefaults(suiteName: suite))
            let movie = folder.appendingPathComponent("01 Media catalog.mkv"), subtitle = folder.appendingPathComponent("02 Source.srt")
            try "1\n00:00:01,000 --> 00:00:03,000\nSynthetic catalog cue\n\n2\n00:00:06,000 --> 00:00:08,000\nSynthetic second cue\n".write(to: subtitle, atomically: true, encoding: .utf8)
            let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
            let generated = try await BackendProcess.run(executable: ffmpeg, arguments: ["-v","error","-f","lavfi","-i","testsrc2=duration=10:size=320x180:rate=10",
                "-f","lavfi","-i","aevalsrc=0.1*sin(2*PI*330*t)|0.2*sin(2*PI*660*t):s=48000:d=10", "-i",subtitle.path,
                "-map","0","-map","1","-map","2","-c:v","libx264","-c:a","aac","-c:s","srt",movie.path])
            #expect(generated.status == 0)
            _ = NSApplication.shared
            let c = PlaybackCoordinator(configuration: .init(softwareRendering: softwareRendering, audioEnabled: false, persistHistory: false),
                playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")), library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")), commandDefaults: defaults)
            let runtime = try #require(c.commandRuntime)
            runtime.videoService = FlayerVideoCommandService(coordinator: c, defaults: defaults)
            let media = FlayerMediaCommandService(coordinator: c, defaults: defaults); runtime.mediaService = media
            runtime.systemService = FlayerSystemCommandService(coordinator: c, defaults: defaults)
            let window = NSWindow(contentRect: .init(x: 100, y: 100, width: 640, height: 360), styleMask: [.titled], backing: .buffered, defer: false)
            window.title = "Flayer 字幕与声音目录验收"; window.isReleasedWhenClosed = false
            window.contentView = c.videoView; if visible { window.orderFront(nil) }
            do {
                try await c.open(.init(source: .url(movie), autoplay: false, enginePreference: .mpv))
                let core = try #require(c.mpv)
                let f = Fixture(folder: folder, movie: movie, suite: suite, defaults: defaults, c: c, runtime: runtime, core: core, media: media, window: window)
                runtime.errorHandler = { [weak f] in f?.errors.append($0.message) }
                f.listener = Task { [weak f] in for await event in c.events { if case .error(let error) = event { f?.errors.append(error.message) } } }
                try await f.wait { c.model.selectedTracks[.subtitle] != nil }
                return f
            } catch {
                await c.shutdown(); c.library.close(); window.close(); defaults.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: folder); throw error
            }
        }
        func run(_ key: String) throws {
            lastCommand = key
            let id = FlayerCommandID(rawValue: "flayer.menu." + key)
            let state = try #require(runtime.state(of: id), "Missing state for \(key)")
            #expect(state.isEnabled, "\(key) disabled: \(state.disabledReason ?? "unknown")")
            guard state.isEnabled else { throw MPVBackendError.invalidInput("Acceptance command disabled: " + key) }
            #expect(runtime.perform(id), "Missing command: \(key)")
        }
        func checked(_ key: String) -> Bool { runtime.state(of: .init(rawValue: "flayer.menu." + key))?.isChecked == true }
        func string(_ name: String) async throws -> String {
            let value = try await core.propertyString(name)
            return try #require(value, "Missing native property \(name)")
        }
        func number(_ name: String) async throws -> Double {
            let value = try await core.propertyDouble(name)
            return try #require(value, "Missing native property \(name)")
        }
        func wait(_ predicate: () async throws -> Bool) async throws {
            for _ in 0..<300 { if try await predicate() { return }; try await Task.sleep(nanoseconds: 10_000_000) }
            Issue.record("Native media acceptance timed out after \(lastCommand); errors: \(errors)")
            throw MPVBackendError.timedOut
        }
        func finish() async throws {
            // Drain native publications before checking asynchronous errors.
            _ = await core.playbackSnapshot(); await Task.yield()
            #expect(errors.isEmpty, "Native media errors: \(errors)")
            await close()
        }
        func close() async {
            runtime.shutdown(); await c.shutdown(); c.library.close(); listener?.cancel(); window.close()
            defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder)
        }
    }
}
