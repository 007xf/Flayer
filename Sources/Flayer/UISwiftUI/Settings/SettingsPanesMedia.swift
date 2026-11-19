import SwiftUI
import AppKit

// MARK: - Video pane

struct VideoSettingsPane: View {
    @Environment(\.playerTheme) private var theme
    @ObservedObject var store: SettingsStore

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsPaneHeader(title: L("settings.video", "Video"),
                               subtitle: L("settings.videoSubtitle", "Rendering, geometry, color adjustments and pixel-shader processing"))
            SettingsGroup(L("settings.rendering", "Rendering")) {
                SettingsRow(L("settings.renderer", "Video renderer")) {
                    Picker("", selection: settingsBinding(store, \.video.renderer)) {
                        Text("Metal (native)").tag("metal")
                        Text("AVFoundation").tag("avfoundation")
                        Text("Software").tag("software")
                    }
                    .labelsHidden()
                    .frame(width: 200)
                }
                SettingsToggleRow(label: L("settings.hardwareAcceleration", "Hardware acceleration"),
                                  store: store, keyPath: \.video.hardwareAcceleration)
                SettingsRow(L("settings.deinterlace", "Deinterlace")) {
                    Picker("", selection: settingsBinding(store, \.video.deinterlace)) {
                        ForEach(DeinterlaceMode.allCases, id: \.self) { mode in
                            Text(mode.rawValue.capitalized).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 200)
                }
                SettingsRow(L("settings.scaling", "Scaling algorithm")) {
                    Picker("", selection: settingsBinding(store, \.video.scaling)) {
                        Text("Bilinear").tag("bilinear")
                        Text("Bicubic").tag("bicubic")
                        Text("Lanczos").tag("lanczos")
                        Text("Nearest").tag("nearest")
                    }
                    .labelsHidden()
                    .frame(width: 200)
                }
            }
            SettingsGroup(L("settings.geometry", "Geometry")) {
                SettingsRow(L("settings.aspect", "Aspect ratio")) {
                    Picker("", selection: settingsBinding(store, \.video.aspectRatio)) {
                        Text(L("aspect.original", "Original")).tag(AspectRatioMode.original)
                        Text("16:9").tag(AspectRatioMode.ratio16x9)
                        Text("4:3").tag(AspectRatioMode.ratio4x3)
                        Text(L("aspect.fill", "Fill screen")).tag(AspectRatioMode.fillScreen)
                        Text(L("aspect.custom", "Custom")).tag(AspectRatioMode.custom)
                    }
                    .labelsHidden()
                    .frame(width: 200)
                }
                SettingsSliderRow(label: L("settings.customAspect", "Custom aspect ratio"),
                                  description: L("settings.customAspectHint", "Used when aspect ratio is set to Custom (e.g. 2.35 for cinemascope)."),
                                  value: settingsBinding(store, \.video.customAspect),
                                  range: 0.5...4.0, step: 0.01, format: "%.2f", suffix: " : 1")
                SettingsRow(L("settings.rotate", "Rotation")) {
                    Picker("", selection: settingsBinding(store, \.video.rotate)) {
                        Text("0°").tag(0)
                        Text("90°").tag(90)
                        Text("180°").tag(180)
                        Text("270°").tag(270)
                    }
                    .labelsHidden()
                    .frame(width: 200)
                }
                SettingsToggleRow(label: L("settings.flipH", "Flip horizontally"), store: store, keyPath: \.video.flipHorizontal)
                SettingsToggleRow(label: L("settings.flipV", "Flip vertically"), store: store, keyPath: \.video.flipVertical)
            }
            SettingsGroup(L("settings.color", "Color")) {
                SettingsSliderRow(label: L("settings.brightness", "Brightness"),
                                  value: settingsBinding(store, \.video.brightness), range: -1...1, step: 0.01)
                SettingsSliderRow(label: L("settings.contrast", "Contrast"),
                                  value: settingsBinding(store, \.video.contrast), range: 0...2, step: 0.01)
                SettingsSliderRow(label: L("settings.saturation", "Saturation"),
                                  value: settingsBinding(store, \.video.saturation), range: 0...2, step: 0.01)
                SettingsSliderRow(label: L("settings.hue", "Hue"),
                                  value: settingsBinding(store, \.video.hue), range: -180...180, step: 1, format: "%.0f", suffix: "°")
                SettingsSliderRow(label: L("settings.gamma", "Gamma"),
                                  value: settingsBinding(store, \.video.gamma), range: 0.2...4, step: 0.01)
                SettingsSliderRow(label: L("settings.sharpen", "Sharpen"),
                                  value: settingsBinding(store, \.video.sharpen), range: 0...2, step: 0.01)
                SettingsSliderRow(label: L("settings.denoise", "Denoise"),
                                  value: settingsBinding(store, \.video.denoise), range: 0...1, step: 0.01)
                SettingsToggleRow(label: L("settings.nightVision", "Night vision"), store: store, keyPath: \.video.nightVision)
                SettingsHint(text: L("settings.colorHint",
                                     "Color processing is applied by the Metal effect pipeline when hardware acceleration is enabled; otherwise values are stored and applied on the next playback."))
            }
            SettingsGroup(L("settings.levels", "Levels (advanced)")) {
                SettingsSliderRow(label: L("settings.inputMin", "Input black"),
                                  value: settingsBinding(store, \.video.levels.inputMin), range: 0...0.5, step: 0.01)
                SettingsSliderRow(label: L("settings.inputMax", "Input white"),
                                  value: settingsBinding(store, \.video.levels.inputMax), range: 0.5...1, step: 0.01)
                SettingsSliderRow(label: L("settings.gamma", "Gamma"),
                                  value: settingsBinding(store, \.video.levels.gamma), range: 0.2...4, step: 0.01)
                SettingsSliderRow(label: L("settings.outputMin", "Output black"),
                                  value: settingsBinding(store, \.video.levels.outputMin), range: 0...0.5, step: 0.01)
                SettingsSliderRow(label: L("settings.outputMax", "Output white"),
                                  value: settingsBinding(store, \.video.levels.outputMax), range: 0.5...1, step: 0.01)
            }
            SettingsGroup(L("settings.procamp", "ProcAmp")) {
                SettingsSliderRow(label: L("settings.brightness", "Brightness"),
                                  value: settingsBinding(store, \.video.procamp.brightness), range: -1...1, step: 0.01)
                SettingsSliderRow(label: L("settings.contrast", "Contrast"),
                                  value: settingsBinding(store, \.video.procamp.contrast), range: 0...2, step: 0.01)
                SettingsSliderRow(label: L("settings.saturation", "Saturation"),
                                  value: settingsBinding(store, \.video.procamp.saturation), range: 0...2, step: 0.01)
                SettingsSliderRow(label: L("settings.hue", "Hue"),
                                  value: settingsBinding(store, \.video.procamp.hue), range: -180...180, step: 1, format: "%.0f", suffix: "°")
            }
        }
    }
}

// MARK: - Audio pane

struct AudioSettingsPane: View {
    @Environment(\.playerTheme) private var theme
    @ObservedObject var store: SettingsStore

    private let bands: [(String, Int)] = [
        ("31", 0), ("62", 1), ("125", 2), ("250", 3), ("500", 4),
        ("1k", 5), ("2k", 6), ("4k", 7), ("8k", 8), ("16k", 9)
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsPaneHeader(title: L("settings.audio", "Audio"),
                               subtitle: L("settings.audioSubtitle", "Output volume, equalizer, normalization, delay and channel handling"))
            SettingsGroup(L("settings.volume", "Volume")) {
                SettingsSliderRow(label: L("settings.volume", "Volume"),
                                  value: Binding(get: { Double(store.settings.audio.volume) },
                                                 set: { store.settings.audio.volume = Float(min(max($0, 0), 1)) }),
                                  range: 0...1, step: 0.01, format: "%.0f", suffix: " %")
                SettingsToggleRow(label: L("settings.muted", "Mute"), store: store, keyPath: \.audio.muted)
            }
            SettingsGroup(L("settings.equalizer", "Equalizer")) {
                SettingsToggleRow(label: L("settings.equalizer", "Enable equalizer"), store: store, keyPath: \.audio.equalizerEnabled)
                SettingsRow(L("settings.eqPreset", "Preset")) {
                    Picker("", selection: settingsBinding(store, \.audio.equalizerPreset)) {
                        Text("Flat").tag("flat")
                        Text("Rock").tag("rock")
                        Text("Pop").tag("pop")
                        Text("Classical").tag("classical")
                        Text("Jazz").tag("jazz")
                        Text("Vocal").tag("vocal")
                        Text("Custom").tag("custom")
                    }
                    .labelsHidden()
                    .frame(width: 200)
                }
                VStack(spacing: 4) {
                    ForEach(bands, id: \.1) { label, index in
                        HStack(spacing: 8) {
                            Text(label + " Hz")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .frame(width: 52, alignment: .trailing)
                            Slider(value: bandBinding(index), in: -12...12, step: 0.5)
                            Text(String(format: "%+.1f dB", bandValue(index)))
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .frame(width: 62, alignment: .trailing)
                        }
                        .padding(.horizontal, 12)
                    }
                }
                .padding(.vertical, 6)
            }
            SettingsGroup(L("settings.normalize", "Normalization and channels")) {
                SettingsToggleRow(label: L("settings.normalize", "Normalize volume"), store: store, keyPath: \.audio.normalize)
                SettingsToggleRow(label: L("settings.replayGain", "ReplayGain"), store: store, keyPath: \.audio.replayGain)
                SettingsStepperRow(label: L("settings.audioDelay", "Audio delay"),
                                   description: L("settings.audioDelayHint", "Positive values delay audio to match video."),
                                   value: settingsBinding(store, \.audio.audioDelayMs),
                                   range: -5000...5000, suffix: " ms")
                SettingsRow(L("settings.channels", "Channels")) {
                    Picker("", selection: settingsBinding(store, \.audio.channels)) {
                        Text("Stereo").tag("stereo")
                        Text("Mono").tag("mono")
                        Text("5.1").tag("5.1")
                        Text("7.1").tag("7.1")
                    }
                    .labelsHidden()
                    .frame(width: 200)
                }
                SettingsToggleRow(label: L("settings.passthrough", "Bitstream passthrough (S/PDIF)"),
                                  store: store, keyPath: \.audio.passthrough)
                SettingsToggleRow(label: L("settings.downmix", "Downmix to stereo"), store: store, keyPath: \.audio.downmix)
            }
        }
    }

    private func bandValue(_ index: Int) -> Double {
        let bands = store.settings.audio.equalizerBands
        guard index < bands.count else { return 0 }
        return Double(bands[index])
    }

    private func bandBinding(_ index: Int) -> Binding<Double> {
        Binding(
            get: { bandValue(index) },
            set: { value in
                var bands = store.settings.audio.equalizerBands
                guard index < bands.count else { return }
                bands[index] = Float(value)
                store.settings.audio.equalizerBands = bands
                store.settings.audio.equalizerPreset = "custom"
            }
        )
    }
}

// MARK: - Subtitles pane

struct SubtitleSettingsPane: View {
    @Environment(\.playerTheme) private var theme
    @ObservedObject var store: SettingsStore

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsPaneHeader(title: L("settings.subtitles", "Subtitles"),
                               subtitle: L("settings.subtitlesSubtitle", "Rendering style, encoding, synchronization and AI transcription"))
            SettingsGroup(L("settings.subtitleBehavior", "Subtitle handling")) {
                SettingsToggleRow(label: L("settings.subtitleAutoLoad", "Auto-load subtitles"), store: store, keyPath: \.subtitles.autoLoad)
                SettingsRow(L("settings.subtitleEncoding", "Text encoding")) {
                    Picker("", selection: settingsBinding(store, \.subtitles.encoding)) {
                        Text("Auto").tag("auto")
                        Text("UTF-8").tag("utf-8")
                        Text("CP949 (Korean)").tag("cp949")
                        Text("CP936 (Simplified Chinese)").tag("cp936")
                        Text("CP932 (Japanese)").tag("cp932")
                        Text("Windows-1252").tag("cp1252")
                    }
                    .labelsHidden()
                    .frame(width: 200)
                }
                SettingsToggleRow(label: L("settings.assRendering", "ASS/SSA styled rendering"),
                                  store: store, keyPath: \.subtitles.assRendering)
            }
            SettingsGroup(L("settings.subtitleStyle", "Style")) {
                SettingsTextFieldRow(label: L("settings.subtitleFont", "Font"),
                                     description: L("settings.subtitleFontHint", "PostScript family name; falls back to the system font."),
                                     text: settingsBinding(store, \.subtitles.fontName),
                                     placeholder: "Helvetica Neue", width: 200)
                SettingsSliderRow(label: L("settings.subtitleSize", "Size"),
                                  value: settingsBinding(store, \.subtitles.fontSize),
                                  range: 12...120, step: 1, format: "%.0f", suffix: " pt")
                SettingsColorRow(label: L("settings.subtitleColor", "Text color"),
                                 hex: settingsBinding(store, \.subtitles.primaryColor))
                SettingsColorRow(label: L("settings.subtitleOutline", "Outline color"),
                                 hex: settingsBinding(store, \.subtitles.outlineColor))
                SettingsSliderRow(label: L("settings.subtitleOutlineWidth", "Outline width"),
                                  value: settingsBinding(store, \.subtitles.outlineWidth),
                                  range: 0...8, step: 0.5, format: "%.1f", suffix: " px")
                SettingsToggleRow(label: L("settings.subtitleShadow", "Shadow"), store: store, keyPath: \.subtitles.shadow)
                SettingsToggleRow(label: L("settings.strokeOnly", "Outline only (no fill)"), store: store, keyPath: \.subtitles.strokeOnly)
                SettingsSliderRow(label: L("settings.subtitleMargin", "Bottom margin"),
                                  value: settingsBinding(store, \.subtitles.bottomMargin),
                                  range: 0...300, step: 1, format: "%.0f", suffix: " px")
                SettingsSliderRow(label: L("settings.lineSpacing", "Line spacing"),
                                  value: settingsBinding(store, \.subtitles.lineSpacing),
                                  range: 0.8...2.5, step: 0.05)
                SettingsSliderRow(label: L("settings.subtitleOpacity", "Opacity"),
                                  value: settingsBinding(store, \.subtitles.opacity),
                                  range: 0.1...1, step: 0.05)
            }
            SettingsGroup(L("settings.subtitleSync", "Synchronization")) {
                SettingsSliderRow(label: L("settings.subtitleOffset", "Subtitle delay"),
                                  value: settingsBinding(store, \.subtitles.timeOffsetSeconds),
                                  range: -30...30, step: 0.1, format: "%+.1f", suffix: " s")
                SettingsHint(text: L("settings.subtitleSyncHint",
                                     "Ctrl+wheel seeks video; the subtitle delay buttons on the control bar adjust the active subtitle track. ID_SUBITITLE_DELAY_PLUS/MINUS are mapped to +/- 0.5s."))
            }
            SettingsGroup(L("settings.aiSubtitle", "AI transcription")) {
                SettingsToggleRow(label: L("settings.aiSubtitle", "Transcribe audio with Whisper"),
                                  store: store, keyPath: \.subtitles.aiTranscriptionEnabled)
                SettingsTextFieldRow(label: L("settings.aiModel", "Whisper model"),
                                     text: settingsBinding(store, \.subtitles.aiModelPath),
                                     placeholder: "ggml-base.bin", width: 240)
                SettingsTextFieldRow(label: L("settings.aiLanguage", "Transcription language"),
                                     text: settingsBinding(store, \.subtitles.aiLanguage),
                                     placeholder: "auto", width: 120)
                SettingsToggleRow(label: L("settings.translate", "Translate subtitles"), store: store, keyPath: \.subtitles.translateEnabled)
                SettingsTextFieldRow(label: L("settings.translateTarget", "Target language"),
                                     text: settingsBinding(store, \.subtitles.translateTargetLanguage),
                                     placeholder: "zh-Hans", width: 120)
                SettingsHint(text: L("settings.aiHint",
                                     "Whisper transcription uses the Speech framework and the bundled Module/Whisper model layout. Transcription runs on the native Speech framework."))
            }
        }
    }
}

// MARK: - Capture pane

struct CaptureSettingsPane: View {
    @Environment(\.playerTheme) private var theme
    @ObservedObject var store: SettingsStore

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsPaneHeader(title: L("settings.capture", "Capture"),
                               subtitle: L("settings.captureSubtitle", "Snapshots, video recording, screen capture and broadcast settings"))
            SettingsGroup(L("settings.snapshot", "Snapshot")) {
                SettingsFolderRow(label: L("settings.snapshotFolder", "Snapshot folder"),
                                  path: settingsBinding(store, \.capture.snapshotFolder))
                SettingsRow(L("settings.snapshotFormat", "Format")) {
                    Picker("", selection: settingsBinding(store, \.capture.snapshotFormat)) {
                        Text("PNG").tag("png")
                        Text("JPEG").tag("jpg")
                        Text("BMP").tag("bmp")
                    }
                    .labelsHidden()
                    .frame(width: 160)
                }
            }
            SettingsGroup(L("settings.recording", "Video recording")) {
                SettingsFolderRow(label: L("settings.videoFolder", "Recording folder"),
                                  path: settingsBinding(store, \.capture.videoFolder))
                SettingsRow(L("settings.videoFormat", "Container")) {
                    Picker("", selection: settingsBinding(store, \.capture.videoFormat)) {
                        Text("MP4 (H.264)").tag("mp4")
                        Text("MOV (H.264)").tag("mov")
                    }
                    .labelsHidden()
                    .frame(width: 160)
                }
                SettingsStepperRow(label: L("settings.videoBitrate", "Bitrate"),
                                   value: settingsBinding(store, \.capture.videoBitRate),
                                   range: 1_000_000...60_000_000, suffix: " bps")
                SettingsRow(L("settings.recordingFPS", "Frame rate")) {
                    Picker("", selection: settingsBinding(store, \.capture.recordingFPS)) {
                        Text("24 fps").tag(24)
                        Text("30 fps").tag(30)
                        Text("60 fps").tag(60)
                    }
                    .labelsHidden()
                    .frame(width: 160)
                }
                SettingsToggleRow(label: L("settings.captureAudio", "Include audio"), store: store, keyPath: \.capture.includeAudio)
            }
            SettingsGroup(L("settings.screenCapture", "Screen capture")) {
                SettingsToggleRow(label: L("settings.screenCapture", "Enable screen capture"), store: store, keyPath: \.capture.screenCapture)
                SettingsToggleRow(label: L("settings.captureAudio", "Capture system audio"), store: store, keyPath: \.capture.screenCaptureAudio)
                SettingsRow(L("settings.captureHotkey", "Capture hotkey")) {
                    HotkeyRecorderField(shortcut: store.settings.capture.captureHotkey) { shortcut in
                        store.settings.capture.captureHotkey = HotkeyParser.normalize(shortcut)
                    }
                }
                SettingsHint(text: L("settings.screenCaptureHint",
                                     "Screen capture uses ScreenCaptureKit (macOS 14). Broadcast streaming (Windows RTMP/HTTP server APIs) is not available on macOS."))
            }
        }
    }
}
