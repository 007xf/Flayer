import AppKit
import UniformTypeIdentifiers

// MARK: - Settings panes (native AppKit)
//
// One static factory per preference tab. Sections follow the option groups
// of the classic player; rows are ordinary AppKit controls
// that write straight into SettingsStore.

@MainActor
enum SettingsPanes {

    // MARK: General

    static func general(app: AppState, actions: SettingsActions) -> [NSView] {
        let store = app.settings
        let languageCodes = availableLanguageCodes()
        var languageOptions: [(title: String, value: String)] = languageCodes.map {
            (Locale.current.localizedString(forIdentifier: $0) ?? $0, $0)
        }
        if languageOptions.isEmpty { languageOptions = [("English", "en")] }

        return [
            SettingsUI.section("Language", rows: [
                SettingsUI.popup("Language",
                                 detail: "UI language. classic language tables are reused when available.",
                                 options: languageOptions,
                                 selected: store.settings.general.language) { code in
                    store.settings.general.language = code
                    Localization.shared.setLocale(code)
                    app.osd("Language: " + (Locale.current.localizedString(forIdentifier: code) ?? code))
                }
            ]),
            SettingsUI.section("Startup behavior", rows: [
                SettingsUI.toggle("Allow only one instance", detail: "Reuses the launch coordinator to forward files to the running player.",
                                  value: store.settings.general.singleInstance) { store.settings.general.singleInstance = $0 },
                SettingsUI.toggle("Show tray icon", value: store.settings.general.showTrayIcon) { store.settings.general.showTrayIcon = $0 },
                SettingsUI.toggle("Save configuration on exit", value: store.settings.general.saveConfigOnExit) { store.settings.general.saveConfigOnExit = $0 },
                SettingsUI.toggle("Remember last opened folder", value: store.settings.general.rememberLastFolder) { store.settings.general.rememberLastFolder = $0 },
                SettingsUI.folderRow("Default media folder", path: store.settings.general.lastFolder) { store.settings.general.lastFolder = $0 }
            ]),
            SettingsUI.section("Configuration", rows: [
                SettingsUI.buttonsRow("Configuration file", detail: "Stored in ~/Library/Application Support/Flayer/settings.json",
                                      buttons: [
                                        SettingsUI.button("Reveal in Finder") {
                                            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
                                            NSWorkspace.shared.activateFileViewerSelecting([base.appendingPathComponent("Flayer")])
                                        }
                                      ]),
                SettingsUI.hint("Preferences save automatically (debounced) and can be moved between machines with Import/Export in the footer.")
            ])
        ]
    }

    // MARK: Playback

    static func playback(app: AppState, actions: SettingsActions) -> [NSView] {
        let store = app.settings
        return [
            SettingsUI.section("Startup and resume", rows: [
                SettingsUI.toggle("Auto play", value: store.settings.playback.autoPlay) { store.settings.playback.autoPlay = $0 },
                SettingsUI.toggle("Resume playback position", value: store.settings.playback.resumePlayback) { store.settings.playback.resumePlayback = $0 },
                SettingsUI.toggle("Start paused", value: store.settings.playback.startPaused) { store.settings.playback.startPaused = $0 },
                SettingsUI.toggle("Auto-load next file", value: store.settings.playback.autoLoadNext) { store.settings.playback.autoLoadNext = $0 },
                SettingsUI.toggle("Close player after playback ends", value: store.settings.playback.closeAfterPlayback) { store.settings.playback.closeAfterPlayback = $0 }
            ]),
            SettingsUI.section("FFmpeg fallback", rows: [
                SettingsUI.toggle("Transcode unsupported containers with FFmpeg", value: store.settings.playback.ffmpegFallback) {
                    store.settings.playback.ffmpegFallback = $0
                },
                SettingsUI.textField("ffmpeg path", value: store.settings.playback.ffmpegPath) {
                    store.settings.playback.ffmpegPath = $0
                }
            ]),
            SettingsUI.section("Seek steps", rows: [
                SettingsUI.slider("Seek step", detail: "Arrow key / control bar seek step.",
                                  value: store.settings.playback.seekStepSeconds, range: 1...60, format: "%.0f", suffix: " s") { store.settings.playback.seekStepSeconds = $0 },
                SettingsUI.slider("Small seek step", value: store.settings.playback.smallSeekStepSeconds,
                                  range: 0.1...10, format: "%.1f", suffix: " s") { store.settings.playback.smallSeekStepSeconds = $0 },
                SettingsUI.slider("Skip forward", value: store.settings.playback.skipForwardSeconds,
                                  range: 5...300, format: "%.0f", suffix: " s") { store.settings.playback.skipForwardSeconds = $0 },
                SettingsUI.slider("Skip backward", value: store.settings.playback.skipBackwardSeconds,
                                  range: 5...300, format: "%.0f", suffix: " s") { store.settings.playback.skipBackwardSeconds = $0 }
            ]),
            SettingsUI.section("Playback speed", rows: [
                SettingsUI.slider("Default speed",
                                  value: Double(store.settings.playback.defaultSpeed),
                                  range: 0.25...4, format: "%.2f", suffix: "x") { value in
                    store.settings.playback.defaultSpeed = Float(value)
                    app.playback.setRate(Float(value))
                },
                SettingsUI.toggle("Remember speed per file", value: store.settings.playback.rememberSpeed) { store.settings.playback.rememberSpeed = $0 }
            ]),
            SettingsUI.section("Repeat", rows: [
                SettingsUI.popup("Repeat mode",
                                 options: [("Off", "none"), ("Repeat one", "one"), ("Repeat all", "all")],
                                 selected: store.settings.playback.loopMode.rawValue) { raw in
                    let mode = LoopMode(rawValue: raw) ?? .none
                    store.settings.playback.loopMode = mode
                    switch mode {
                    case .none: app.playlist.repeatMode = .none
                    case .one: app.playlist.repeatMode = .one
                    case .all: app.playlist.repeatMode = .all
                    }
                }
            ])
        ]
    }

    // MARK: Video

    static func video(app: AppState, actions: SettingsActions) -> [NSView] {
        let store = app.settings
        let aspects: [(String, String)] = [("Original", "original"), ("16:9", "ratio16x9"), ("4:3", "ratio4x3"),
                                           ("Fill screen", "fillScreen"), ("Custom", "custom")]
        let deinterlace = DeinterlaceMode.allCases.map { ($0.rawValue.capitalized, $0.rawValue) }
        let v = store.settings.video
        return [
            SettingsUI.section("Rendering", rows: [
                SettingsUI.popup("Video renderer",
                                 options: [("Metal (native)", "metal"), ("AVFoundation", "avfoundation"), ("Software", "software")],
                                 selected: v.renderer) { store.settings.video.renderer = $0 },
                SettingsUI.toggle("Hardware acceleration", value: v.hardwareAcceleration) { store.settings.video.hardwareAcceleration = $0 },
                SettingsUI.popup("Deinterlace", options: deinterlace, selected: v.deinterlace.rawValue) {
                    store.settings.video.deinterlace = DeinterlaceMode(rawValue: $0) ?? .auto
                },
                SettingsUI.popup("Scaling algorithm",
                                 options: [("Bilinear", "bilinear"), ("Bicubic", "bicubic"), ("Lanczos", "lanczos"), ("Nearest", "nearest")],
                                 selected: v.scaling) { store.settings.video.scaling = $0 }
            ]),
            SettingsUI.section("Geometry", rows: [
                SettingsUI.popup("Aspect ratio", options: aspects, selected: v.aspectRatio.rawValue) {
                    store.settings.video.aspectRatio = AspectRatioMode(rawValue: $0) ?? .original
                },
                SettingsUI.slider("Custom aspect ratio", detail: "Used when aspect ratio is Custom (e.g. 2.35 for cinemascope).",
                                  value: v.customAspect, range: 0.5...4, format: "%.2f") { store.settings.video.customAspect = $0 },
                SettingsUI.popup("Rotation",
                                 options: [("0°", "0"), ("90°", "90"), ("180°", "180"), ("270°", "270")],
                                 selected: String(v.rotate)) { store.settings.video.rotate = Int($0) ?? 0 },
                SettingsUI.toggle("Flip horizontally", value: v.flipHorizontal) { store.settings.video.flipHorizontal = $0 },
                SettingsUI.toggle("Flip vertically", value: v.flipVertical) { store.settings.video.flipVertical = $0 }
            ]),
            SettingsUI.section("Color", rows: [
                SettingsUI.slider("Brightness", value: v.brightness, range: -1...1, format: "%.2f") { store.settings.video.brightness = $0 },
                SettingsUI.slider("Contrast", value: v.contrast, range: 0...2, format: "%.2f") { store.settings.video.contrast = $0 },
                SettingsUI.slider("Saturation", value: v.saturation, range: 0...2, format: "%.2f") { store.settings.video.saturation = $0 },
                SettingsUI.slider("Hue", value: v.hue, range: -180...180, format: "%.0f", suffix: "°") { store.settings.video.hue = $0 },
                SettingsUI.slider("Gamma", value: v.gamma, range: 0.2...4, format: "%.2f") { store.settings.video.gamma = $0 },
                SettingsUI.slider("Sharpen", value: v.sharpen, range: 0...2, format: "%.2f") { store.settings.video.sharpen = $0 },
                SettingsUI.slider("Denoise", value: v.denoise, range: 0...1, format: "%.2f") { store.settings.video.denoise = $0 },
                SettingsUI.toggle("Night vision", value: v.nightVision) { store.settings.video.nightVision = $0 }
            ]),
            SettingsUI.section("Levels and ProcAmp (advanced)", rows: [
                SettingsUI.slider("Input black", value: v.levels.inputMin, range: 0...0.5, format: "%.2f") { store.settings.video.levels.inputMin = $0 },
                SettingsUI.slider("Input white", value: v.levels.inputMax, range: 0.5...1, format: "%.2f") { store.settings.video.levels.inputMax = $0 },
                SettingsUI.slider("Levels gamma", value: v.levels.gamma, range: 0.2...4, format: "%.2f") { store.settings.video.levels.gamma = $0 },
                SettingsUI.slider("Output black", value: v.levels.outputMin, range: 0...0.5, format: "%.2f") { store.settings.video.levels.outputMin = $0 },
                SettingsUI.slider("Output white", value: v.levels.outputMax, range: 0.5...1, format: "%.2f") { store.settings.video.levels.outputMax = $0 },
                SettingsUI.slider("ProcAmp brightness", value: v.procamp.brightness, range: -1...1, format: "%.2f") { store.settings.video.procamp.brightness = $0 },
                SettingsUI.slider("ProcAmp contrast", value: v.procamp.contrast, range: 0...2, format: "%.2f") { store.settings.video.procamp.contrast = $0 },
                SettingsUI.slider("ProcAmp saturation", value: v.procamp.saturation, range: 0...2, format: "%.2f") { store.settings.video.procamp.saturation = $0 },
                SettingsUI.slider("ProcAmp hue", value: v.procamp.hue, range: -180...180, format: "%.0f", suffix: "°") { store.settings.video.procamp.hue = $0 }
            ]),
            SettingsUI.section("HDR and stereoscopic video", rows: [
                SettingsUI.popup("HDR handling",
                                 options: [("Auto (tone map HDR)", HDRMode.auto.rawValue),
                                           ("Off (pass source)", HDRMode.off.rawValue),
                                           ("Force tone map to SDR", HDRMode.toneMapToSDR.rawValue),
                                           ("Passthrough (EDR display)", HDRMode.passthrough.rawValue)],
                                 selected: v.hdrMode.rawValue) {
                    store.settings.video.hdrMode = HDRMode(rawValue: $0) ?? .auto
                },
                SettingsUI.slider("Tone-map target (nits)", value: v.hdrTargetNits, range: 40...400, format: "%.0f") {
                    store.settings.video.hdrTargetNits = $0
                },
                SettingsUI.popup("3D source layout",
                                 options: [("Off", ThreeDMode.off.rawValue), ("Auto (filename/metadata)", ThreeDMode.auto.rawValue),
                                           ("Side by side", ThreeDMode.sideBySide.rawValue), ("Top and bottom", ThreeDMode.topAndBottom.rawValue)],
                                 selected: v.threeDMode.rawValue) {
                    store.settings.video.threeDMode = ThreeDMode(rawValue: $0) ?? .off
                },
                SettingsUI.toggle("Auto-enable 3D mode when a 3D source is detected", value: v.autoEnable3D) {
                    store.settings.video.autoEnable3D = $0
                },
                SettingsUI.popup("Anaglyph output",
                                 options: [("Red / Cyan (anaglyph)", AnaglyphMode.redCyan.rawValue),
                                           ("Green / Magenta (anaglyph)", AnaglyphMode.greenMagenta.rawValue),
                                           ("Left eye only", AnaglyphMode.leftEyeOnly.rawValue),
                                           ("Right eye only", AnaglyphMode.rightEyeOnly.rawValue),
                                           ("Side-by-side output", AnaglyphMode.sideBySideOutput.rawValue),
                                           ("Top-and-bottom output", AnaglyphMode.topBottomOutput.rawValue)],
                                 selected: v.anaglyphMode.rawValue) {
                    store.settings.video.anaglyphMode = AnaglyphMode(rawValue: $0) ?? .redCyan
                },
                SettingsUI.popup("Spherical projection",
                                 options: [("Off", SphericalProjection.off.rawValue),
                                           ("Equirectangular 360", SphericalProjection.equirect360.rawValue),
                                           ("180 half-sphere", SphericalProjection.equirect180.rawValue)],
                                 selected: v.sphericalProjection.rawValue) {
                    store.settings.video.sphericalProjection = SphericalProjection(rawValue: $0) ?? .off
                },
                SettingsUI.slider("Projection FOV", value: v.projectionFOV, range: 30...140, format: "%.0f", suffix: "°") {
                    store.settings.video.projectionFOV = $0
                },
                SettingsUI.slider("Projection yaw", value: v.projectionYaw, range: -180...180, format: "%.0f", suffix: "°") {
                    store.settings.video.projectionYaw = $0
                },
                SettingsUI.slider("Projection pitch", value: v.projectionPitch, range: -90...90, format: "%.0f", suffix: "°") {
                    store.settings.video.projectionPitch = $0
                },
                SettingsUI.toggle("Swap left/right eye images (3D action 1320)", value: v.threeDSwapEyes) {
                    store.settings.video.threeDSwapEyes = $0
                },
                SettingsUI.toggle("Flip 3D output horizontally", value: v.threeDFlipHorizontal) {
                    store.settings.video.threeDFlipHorizontal = $0
                }
            ])
        ]
    }

    // MARK: Audio

    static func audio(app: AppState, actions: SettingsActions) -> [NSView] {
        let store = app.settings
        let a = store.settings.audio
        let effects = (NSApp.delegate as? AppDelegate)?.audioEffects
        var eqRows: [NSView] = [
            SettingsUI.toggle("Enable equalizer", value: a.equalizerEnabled) { store.settings.audio.equalizerEnabled = $0 },
            SettingsUI.popup("Preset",
                             options: [("Flat", "flat"), ("Rock", "rock"), ("Pop", "pop"), ("Classical", "classical"),
                                       ("Jazz", "jazz"), ("Vocal", "vocal"), ("Custom", "custom")],
                             selected: a.equalizerPreset) { preset in
                store.settings.audio.equalizerPreset = preset
                let presetBands = AudioEqualizerPresets.bands(for: preset)
                if !presetBands.isEmpty {
                    store.settings.audio.equalizerBands = presetBands
                    actions.refresh()
                }
            }
        ]
        let bandLabels = ["31", "62", "125", "250", "500", "1k", "2k", "4k", "8k", "16k"]
        for (index, name) in bandLabels.enumerated() {
            let bands = store.settings.audio.equalizerBands
            let current = index < bands.count ? Double(bands[index]) : 0
            eqRows.append(SettingsUI.slider(name + " Hz", value: current, range: -12...12, format: "%+.1f", suffix: " dB") { value in
                var updated = store.settings.audio.equalizerBands
                while updated.count < 10 { updated.append(0) }
                updated[index] = Float(value)
                store.settings.audio.equalizerBands = updated
                store.settings.audio.equalizerPreset = "custom"
            })
        }
        return [
            SettingsUI.section("Volume", rows: [
                SettingsUI.slider("Volume", value: Double(a.volume), range: 0...1, format: "%.0f", suffix: "%") { value in
                    store.settings.audio.volume = Float(min(max(value, 0), 1))
                    app.playback.volume = store.settings.audio.volume
                },
                SettingsUI.toggle("Mute", value: a.muted) { store.settings.audio.muted = $0 }
            ]),
            SettingsUI.section("Equalizer", rows: eqRows),
            SettingsUI.section("Normalization and channels", rows: [
                SettingsUI.toggle("Normalize volume", value: AudioEffectController.legacyNormalizeValue(effects: effects, legacyFlag: a.normalize)) { on in
                    // The loudness migration made the old flag inert under the Flayer frontend: drive the loudness like the command does.
                    AudioEffectController.setLegacyNormalize(on, effects: effects) { store.settings.audio.normalize = $0 }
                },
                SettingsUI.toggle("ReplayGain", value: a.replayGain) { store.settings.audio.replayGain = $0 },
                SettingsUI.numberField("Audio delay", detail: "Positive values delay audio to match video.",
                                       value: a.audioDelayMs, range: -5000...5000, suffix: " ms") { store.settings.audio.audioDelayMs = $0 },
                SettingsUI.popup("Channels",
                                 options: [("Stereo", "stereo"), ("Mono", "mono"), ("5.1", "5.1"), ("7.1", "7.1")],
                                 selected: a.channels) { store.settings.audio.channels = $0 },
                SettingsUI.toggle("Bitstream passthrough (S/PDIF)", value: a.passthrough) { store.settings.audio.passthrough = $0 },
                SettingsUI.toggle("Downmix to stereo", value: a.downmix) { store.settings.audio.downmix = $0 }
            ])
        ]
    }

    // MARK: Subtitles

    static func subtitles(app: AppState, actions: SettingsActions) -> [NSView] {
        let store = app.settings
        let s = store.settings.subtitles
        return [
            SettingsUI.section("Subtitle handling", rows: [
                SettingsUI.toggle("Auto-load subtitles", value: s.autoLoad) { store.settings.subtitles.autoLoad = $0 },
                SettingsUI.popup("Text encoding",
                                 options: [("Auto", "auto"), ("UTF-8", "utf-8"), ("CP949 (Korean)", "cp949"),
                                           ("CP936 (Simplified Chinese)", "cp936"), ("CP932 (Japanese)", "cp932"),
                                           ("Windows-1252", "cp1252")],
                                 selected: s.encoding) { store.settings.subtitles.encoding = $0 },
                SettingsUI.toggle("ASS/SSA styled rendering", value: s.assRendering) { store.settings.subtitles.assRendering = $0 },
                SettingsUI.toggle("Outline only (no fill)", value: s.strokeOnly) { store.settings.subtitles.strokeOnly = $0 }
            ]),
            SettingsUI.section("Style", rows: [
                SettingsUI.textField("Font", detail: "PostScript family name; falls back to system font.",
                                     value: s.fontName, placeholder: "Helvetica Neue") { store.settings.subtitles.fontName = $0 },
                SettingsUI.slider("Size", value: s.fontSize, range: 12...120, format: "%.0f", suffix: " pt") { store.settings.subtitles.fontSize = $0 },
                SettingsUI.colorRow("Text color", hex: s.primaryColor) { store.settings.subtitles.primaryColor = $0 },
                SettingsUI.colorRow("Outline color", hex: s.outlineColor) { store.settings.subtitles.outlineColor = $0 },
                SettingsUI.slider("Outline width", value: s.outlineWidth, range: 0...8, format: "%.1f", suffix: " px") { store.settings.subtitles.outlineWidth = $0 },
                SettingsUI.toggle("Shadow", value: s.shadow) { store.settings.subtitles.shadow = $0 },
                SettingsUI.slider("Bottom margin", value: s.bottomMargin, range: 0...300, format: "%.0f", suffix: " px") { store.settings.subtitles.bottomMargin = $0 },
                SettingsUI.slider("Line spacing", value: s.lineSpacing, range: 0.8...2.5, format: "%.2f") { store.settings.subtitles.lineSpacing = $0 },
                SettingsUI.slider("Opacity", value: s.opacity, range: 0.1...1, format: "%.2f") { store.settings.subtitles.opacity = $0 }
            ]),
            SettingsUI.section("Synchronization", rows: [
                SettingsUI.slider("Subtitle delay", value: s.timeOffsetSeconds, range: -30...30, format: "%+.1f", suffix: " s") {
                    store.settings.subtitles.timeOffsetSeconds = $0
                    app.subtitles.setDelay($0)
                },
                SettingsUI.hint("Ctrl+wheel seeks video. ID_SUBITITLE_DELAY_PLUS/MINUS hotkeys adjust the live subtitle delay by ±0.5 s.")
            ]),
            SettingsUI.section("3D subtitles", rows: [
                SettingsUI.toggle("3D subtitle mode (red/cyan per-eye)", value: s.threeDSubtitlesEnabled) {
                    store.settings.subtitles.threeDSubtitlesEnabled = $0
                },
                SettingsUI.slider("3D subtitle depth", value: s.threeDSubtitleDepth, range: 0...40, format: "%.0f", suffix: " pt") {
                    store.settings.subtitles.threeDSubtitleDepth = $0
                }
            ]),
            SettingsUI.section("Online subtitles and translation", rows: [
                SettingsUI.toggle("Enable online subtitle search", value: s.onlineSearchEnabled) {
                    store.settings.subtitles.onlineSearchEnabled = $0
                },
                SettingsUI.textField("OpenSubtitles user agent", value: s.openSubtitlesUserAgent) {
                    store.settings.subtitles.openSubtitlesUserAgent = $0
                },
                SettingsUI.popup("Translation provider",
                                 options: [("LibreTranslate (local/server)", TranslationProviderKind.libreTranslate.rawValue),
                                           ("LM Studio (local LLM)", TranslationProviderKind.lmStudio.rawValue)],
                                 selected: s.translationProvider.rawValue) {
                    store.settings.subtitles.translationProvider = TranslationProviderKind(rawValue: $0) ?? .libreTranslate
                },
                SettingsUI.textField("Translation endpoint", value: s.translationEndpoint) {
                    store.settings.subtitles.translationEndpoint = $0
                },
                SettingsUI.textField("LM Studio model", value: s.translationModel) {
                    store.settings.subtitles.translationModel = $0
                },
                SettingsUI.popup("Translate to",
                                 options: [("Chinese (Simplified)", "zh-Hans"), ("English", "en"), ("Japanese", "ja"),
                                           ("Korean", "ko"), ("Spanish", "es"), ("French", "fr"), ("German", "de"), ("Russian", "ru")],
                                 selected: s.translateTargetLanguage) {
                    store.settings.subtitles.translateTargetLanguage = $0
                }
            ]),
            SettingsUI.section("AI transcription (Whisper)", rows: [
                SettingsUI.toggle("Transcribe audio with Whisper", value: s.aiTranscriptionEnabled) { store.settings.subtitles.aiTranscriptionEnabled = $0 },
                SettingsUI.textField("Whisper model", value: s.aiModelPath, placeholder: "ggml-base.bin") { store.settings.subtitles.aiModelPath = $0 },
                SettingsUI.textField("Transcription language", value: s.aiLanguage, placeholder: "auto", width: 120) { store.settings.subtitles.aiLanguage = $0 },
                SettingsUI.toggle("Translate subtitles", value: s.translateEnabled) { store.settings.subtitles.translateEnabled = $0 },
                SettingsUI.textField("Target language", value: s.translateTargetLanguage, placeholder: "zh-Hans", width: 120) { store.settings.subtitles.translateTargetLanguage = $0 },
                SettingsUI.hint("Transcription uses Apple's Speech framework.")
            ])
        ]
    }

    // MARK: Interface / skins

    static func interface(app: AppState, actions: SettingsActions) -> [NSView] {
        let store = app.settings
        let ui = store.settings.ui
        let themeOptions = app.themes.availableThemes.map { (info: ThemeInfo) -> (title: String, value: String) in
            (info.displayName, info.name)
        }
        var skinRows: [NSView] = [
            SettingsUI.popup("Skin / theme", detail: "Bundled native themes or imported classic .dsf skins.",
                             options: themeOptions, selected: ui.themeName) { app.selectTheme($0) },
            SettingsUI.buttonsRow("Skins", buttons: [
                SettingsUI.button("Import .dsf skin…") {
                    let panel = NSOpenPanel()
                    panel.canChooseFiles = true
                    panel.canChooseDirectories = true
                    panel.allowsMultipleSelection = false
                    var types: [UTType] = [.zip]
                    if let dsf = UTType(filenameExtension: "dsf") { types.append(dsf) }
                    panel.allowedContentTypes = types
                    guard panel.runModal() == .OK, let url = panel.url else { return }
                    let theme = app.themes.importSkin(at: url)
                    app.selectTheme(theme.name)
                    let alert = NSAlert()
                    alert.messageText = "Skin imported: " + theme.displayName
                    alert.informativeText = (theme.diagnostics.isEmpty ? "No diagnostics." : theme.diagnostics.joined(separator: "\n"))
                    alert.addButton(withTitle: "OK")
                    alert.runModal()
                    actions.refresh()
                },
                SettingsUI.button("Open skin folder") {
                    NSWorkspace.shared.open(app.themes.themesDirectory)
                }
            ])
        ]
        if let current = app.themes.availableThemes.first(where: { $0.name == ui.themeName }), current.source == .dsf {
            skinRows.append(SettingsUI.buttonsRow("Imported skin", buttons: [
                SettingsUI.button("Remove imported skin") {
                    app.themes.deleteImportedTheme(named: current.name)
                    app.selectTheme("default")
                    actions.refresh()
                }
            ]))
        }
        return [
            SettingsUI.section("Skin / theme", rows: skinRows),
            SettingsUI.section("Audio visualizer", rows: [
                SettingsUI.toggle("Show audio spectrum in the player", value: store.settings.ui.showAudioVisualizer) {
                    store.settings.ui.showAudioVisualizer = $0
                    app.visualizer.isEnabled = $0
                }
            ]),
            SettingsUI.section("On-screen display", rows: [
                SettingsUI.toggle("Show OSD", value: ui.osdEnabled) { store.settings.ui.osdEnabled = $0 },
                SettingsUI.slider("OSD duration", value: ui.osdDurationSeconds, range: 0.5...6, format: "%.2f", suffix: " s") { store.settings.ui.osdDurationSeconds = $0 }
            ]),
            SettingsUI.section("Window behavior", rows: [
                SettingsUI.toggle("Always on top", value: ui.alwaysOnTop) { value in
                    store.settings.ui.alwaysOnTop = value
                    app.toggleAlwaysOnTop()
                },
                SettingsUI.toggle("Borderless window", value: ui.borderless) { store.settings.ui.borderless = $0 },
                SettingsUI.toggle("Double-click for full screen", value: ui.fullscreenOnDoubleClick) { store.settings.ui.fullscreenOnDoubleClick = $0 },
                SettingsUI.toggle("Remember window position", value: ui.rememberWindowPosition) { store.settings.ui.rememberWindowPosition = $0 },
                SettingsUI.toggle("Show status bar", value: ui.showStatusBar) { store.settings.ui.showStatusBar = $0 },
                SettingsUI.toggle("Playlist visible on launch", value: ui.playlistVisible) { store.settings.ui.playlistVisible = $0 }
            ]),
            SettingsUI.section("Playlist and icons", rows: [
                SettingsUI.popup("Playlist position",
                                 options: [("Right", "right"), ("Bottom (docked right on macOS)", "bottom"), ("Left (docked right on macOS)", "left")],
                                 selected: ui.playlistPosition) { store.settings.ui.playlistPosition = $0 },
                SettingsUI.popup("Icon pack",
                                 options: [("New", "new"), ("Classic", "old")],
                                 selected: ui.iconPack) { store.settings.ui.iconPack = $0 }
            ])
        ]
    }

    // MARK: Network

    static func network(app: AppState, actions: SettingsActions) -> [NSView] {
        let store = app.settings
        let n = store.settings.network
        return [
            SettingsUI.section("HTTP", rows: [
                SettingsUI.textField("User agent", value: n.userAgent, width: 380) { store.settings.network.userAgent = $0 },
                SettingsUI.textField("Referer", value: n.referer, placeholder: "https://", width: 380) { store.settings.network.referer = $0 },
                SettingsUI.textField("Extra headers", detail: "One per line, e.g. X-Forwarded-For: 1.2.3.4",
                                     value: n.extraHeaders, placeholder: "Key: Value", width: 380) { store.settings.network.extraHeaders = $0 },
                SettingsUI.textField("Proxy", detail: "host:port or http://host:port", value: n.proxy, width: 240) { store.settings.network.proxy = $0 }
            ]),
            SettingsUI.section("Streaming", rows: [
                SettingsUI.slider("Buffer", value: n.bufferSeconds, range: 1...60, format: "%.0f", suffix: " s") { store.settings.network.bufferSeconds = $0 },
                SettingsUI.slider("Connection timeout", value: n.timeoutSeconds, range: 5...120, format: "%.0f", suffix: " s") { store.settings.network.timeoutSeconds = $0 },
                SettingsUI.hint("Streams are opened with AVFoundation. Network protocols AVFoundation cannot handle are reported as unsupported at play time.")
            ])
        ]
    }

    // MARK: Library

    static func library(app: AppState, actions: SettingsActions) -> [NSView] {
        let store = app.settings
        let l = store.settings.library
        var folderRows: [NSView] = []
        for folder in l.folders {
            folderRows.append(SettingsUI.buttonsRow(folder, buttons: [
                SettingsUI.button("Remove") {
                    store.settings.library.folders.removeAll { $0 == folder }
                    actions.refresh()
                }
            ]))
        }
        if folderRows.isEmpty {
            folderRows.append(SettingsUI.hint("No folders added yet. Add a folder to let the library index media files."))
        }
        folderRows.append(SettingsUI.buttonsRow("Add library folder", buttons: [
            SettingsUI.button("Add folder") {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                if panel.runModal() == .OK, let url = panel.url, !store.settings.library.folders.contains(url.path) {
                    store.settings.library.folders.append(url.path)
                    actions.refresh()
                }
            }
        ]))
        return [
            SettingsUI.section("Media library", rows: [
                SettingsUI.toggle("Enable media library", value: l.enabled) { store.settings.library.enabled = $0 },
                SettingsUI.toggle("Scan folders on launch", value: l.autoScanOnLaunch) { store.settings.library.autoScanOnLaunch = $0 },
                SettingsUI.toggle("Generate thumbnails", value: l.thumbnails) { store.settings.library.thumbnails = $0 },
                SettingsUI.numberField("Recent items limit", value: l.recentLimit, range: 20...2000) { store.settings.library.recentLimit = $0 }
            ]),
            SettingsUI.section("Library folders", rows: folderRows)
        ]
    }

    // MARK: Capture

    static func capture(app: AppState, actions: SettingsActions) -> [NSView] {
        let store = app.settings
        let c = store.settings.capture
        return [
            SettingsUI.section("Snapshot", rows: [
                SettingsUI.folderRow("Snapshot folder", path: c.snapshotFolder) { store.settings.capture.snapshotFolder = $0 },
                SettingsUI.popup("Format", options: [("PNG", "png"), ("JPEG", "jpg"), ("BMP", "bmp")],
                                 selected: c.snapshotFormat) { store.settings.capture.snapshotFormat = $0 }
            ]),
            SettingsUI.section("Video recording", rows: [
                SettingsUI.folderRow("Recording folder", path: c.videoFolder) { store.settings.capture.videoFolder = $0 },
                SettingsUI.popup("Container", options: [("MP4 (H.264)", "mp4"), ("MOV (H.264)", "mov")],
                                 selected: c.videoFormat) { store.settings.capture.videoFormat = $0 },
                SettingsUI.numberField("Bitrate", value: c.videoBitRate, range: 1_000_000...60_000_000, suffix: " bps") { store.settings.capture.videoBitRate = $0 },
                SettingsUI.popup("Frame rate", options: [("24 fps", "24"), ("30 fps", "30"), ("60 fps", "60")],
                                 selected: String(c.recordingFPS)) { store.settings.capture.recordingFPS = Int($0) ?? 30 },
                SettingsUI.toggle("Include audio", value: c.includeAudio) { store.settings.capture.includeAudio = $0 }
            ]),
            SettingsUI.section("Screen capture", rows: [
                SettingsUI.toggle("Enable screen capture", value: c.screenCapture) { store.settings.capture.screenCapture = $0 },
                SettingsUI.toggle("Capture system audio", value: c.screenCaptureAudio) { store.settings.capture.screenCaptureAudio = $0 },
                SettingsUI.textField("Capture hotkey", value: c.captureHotkey, placeholder: "F5", width: 140) {
                    store.settings.capture.captureHotkey = normalizeShortcut($0)
                },
                SettingsUI.hint("Screen capture uses ScreenCaptureKit (macOS 14). RTMP broadcast streaming is not available.")
            ])
        ]
    }

    // MARK: Hotkeys

    static func hotkeys(app: AppState, actions: SettingsActions) -> [NSView] {
        let store = app.settings
        var rows: [NSView] = [
            SettingsUI.toggle("Enable hotkeys", detail: "App-level key monitor; system-wide hotkeys are not registered.",
                              value: store.settings.hotkeys.enabled) { store.settings.hotkeys.enabled = $0 }
        ]

        let commands = store.settings.hotkeys.mappings.keys
            .compactMap { CommandID(rawValue: $0) }
            .sorted { $0.rawValue < $1.rawValue }

        for command in commands {
            guard let shortcut = store.settings.hotkeys.mappings[command.rawValue] else { continue }
            let field = NSTextField(string: shortcut)
            field.controlSize = .small
            field.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            field.widthAnchor.constraint(equalToConstant: 170).isActive = true
            if let cell = field.cell as? NSTextFieldCell { cell.sendsActionOnEndEditing = true }
            field.onAction { _ in
                let normalized = normalizeShortcut(field.stringValue)
                guard !normalized.isEmpty else { return }
                if let conflict = store.settings.hotkeys.mappings.first(where: {
                    $0.key != command.rawValue && normalizeShortcut($0.value) == normalized
                }) {
                    let alert = NSAlert()
                    alert.messageText = "Shortcut conflict"
                    alert.informativeText = "Already used by " + displayName(forRawCommand: conflict.key)
                    alert.addButton(withTitle: "OK")
                    alert.runModal()
                    field.stringValue = store.settings.hotkeys.mappings[command.rawValue] ?? ""
                    return
                }
                store.settings.hotkeys.mappings[command.rawValue] = normalized
                field.stringValue = normalized
            }
            let remove = SettingsUI.button("Remove") {
                store.settings.hotkeys.mappings.removeValue(forKey: command.rawValue)
                actions.refresh()
            }
            let control = NSStackView(views: [field, remove])
            control.orientation = .horizontal
            control.alignment = .centerY
            control.spacing = 6
            rows.append(SettingsUI.row(displayName(for: command), detail: command.rawValue, control: control))
        }

        // Add a new shortcut row.
        let commandPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        commandPopup.controlSize = .small
        for command in CommandID.allCases {
            commandPopup.addItem(withTitle: displayName(for: command))
            commandPopup.lastItem?.representedObject = command.rawValue
        }
        commandPopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 220).isActive = true
        let newField = NSTextField(string: "")
        newField.placeholderString = "ctrl+shift+s"
        newField.controlSize = .small
        newField.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        newField.widthAnchor.constraint(equalToConstant: 150).isActive = true
        let addButton = SettingsUI.button("Add") {
            guard let raw = commandPopup.selectedItem?.representedObject as? String else { return }
            let normalized = normalizeShortcut(newField.stringValue)
            guard !normalized.isEmpty else { return }
            store.settings.hotkeys.mappings[raw] = normalized
            actions.refresh()
        }
        let addStack = NSStackView(views: [commandPopup, newField, addButton])
        addStack.orientation = .horizontal
        addStack.alignment = .centerY
        addStack.spacing = 6
        rows.append(SettingsUI.row("Add shortcut", detail: "Format: ctrl+shift+s, space, F5, right…", control: addStack))
        rows.append(SettingsUI.buttonsRow("Defaults", buttons: [
            SettingsUI.button("Restore default shortcuts") {
                store.settings.hotkeys.mappings = HotkeySettings().mappings
                actions.refresh()
            }
        ]))

        return [
            SettingsUI.section("Keyboard shortcuts", rows: rows),
            SettingsUI.hint("Storage format: ID_* command identifier -> normalized shortcut. Special keys are handled by the player's key monitor fallback.")
        ]
    }

    // MARK: About

    // MARK: Codecs / modules

    static func codecs(app: AppState, actions: SettingsActions) -> [NSView] {
        let store = app.settings
        let ffmpegPath = store.settings.playback.ffmpegPath
        let ffmpegAvailable = FileManager.default.isExecutableFile(atPath: ffmpegPath)
        let cache = FFmpegTranscoder.cacheSizeMB()
        return [
            SettingsUI.section("Built-in decoding (AVFoundation / VideoToolbox)", rows: [
                SettingsUI.hint("H.264, HEVC, ProRes and system-dependent AV1 decode through VideoToolbox; AAC/ALAC/MP3/FLAC through CoreAudio."),
                SettingsUI.hint("HDR: PQ / HLG / HDR10+ dynamic metadata parsed; Dolby Vision depends on the system decoder."),
                SettingsUI.hint("VP8/VP9 and other containers are covered by the FFmpeg fallback below.")
            ]),
            SettingsUI.section("FFmpeg fallback module", rows: [
                SettingsUI.textField("ffmpeg executable", value: ffmpegPath) {
                    store.settings.playback.ffmpegPath = $0
                    actions.refresh()
                },
                SettingsUI.hint(ffmpegAvailable
                                ? "Status: available — MKV/AVI/TS/APE/WV/... are transcoded into the local cache."
                                : "Status: not found — install ffmpeg (brew install ffmpeg) or set the path above."),
                SettingsUI.hint(String(format: "Transcode cache: %.1f MB", cache)),
                SettingsUI.buttonsRow("Cache", buttons: [
                    SettingsUI.button("Clear FFmpeg cache") {
                        FFmpegTranscoder.clearCache()
                        actions.refresh()
                    },
                    SettingsUI.button("Refresh") { actions.refresh() }
                ])
            ]),
            SettingsUI.section("Hardware decoding", rows: [
                SettingsUI.toggle("Prefer hardware decoding (VideoToolbox)",
                                  value: store.settings.video.hardwareAcceleration) {
                    store.settings.video.hardwareAcceleration = $0
                }
            ]),
            SettingsUI.section("Components not available on macOS", rows: [
                SettingsUI.hint("BASS audio modules (APE/FLAC/MPC/WV), vendor encoders and decoder-selection filters are not part of Flayer. Their media formats are covered on macOS by AVFoundation or the FFmpeg fallback.")
            ])
        ]
    }

    static func about(app: AppState, actions: SettingsActions) -> [NSView] {
        let themeCount = app.themes.availableThemes.count
        let commandCount = CommandID.allCases.count
        return [
            SettingsUI.section("Flayer", rows: [
                SettingsUI.row("Version", detail: "Native macOS video player", control: SettingsUI.label(AppInfo.version)),
                SettingsUI.row("Build", control: SettingsUI.label(AppInfo.build)),
                SettingsUI.row("Commands", detail: "Command identifiers", control: SettingsUI.label(String(commandCount) + " CmdIDs")),
                SettingsUI.row("Themes", control: SettingsUI.label(String(themeCount) + " available")),
                SettingsUI.row("Languages", control: SettingsUI.label(String(Localization.shared.availableLocales().count) + " tables"))
            ]),
            SettingsUI.section("Links", rows: [
                SettingsUI.buttonsRow("Configuration", buttons: [
                    SettingsUI.button("Reveal app support folder") {
                        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
                        NSWorkspace.shared.open(base.appendingPathComponent("Flayer"))
                    }
                ])
            ]),
            SettingsUI.section("Notices", rows: [
                SettingsUI.hint("Independent project; not affiliated with, endorsed by or sponsored by any media-player project, streaming service, platform or company."),
                SettingsUI.hint("Optional SwiftUI UI variant: Sources/Flayer/UISwiftUI (requires a full Xcode toolchain; excluded from the SwiftPM build on Command Line Tools machines).")
            ])
        ]
    }

    // MARK: Helpers

    private static func availableLanguageCodes() -> [String] {
        var codes = Set(Localization.shared.availableLocales())
        codes.insert("en")
        codes.formUnion(["zh-Hans", "zh-Hant", "ja", "ko", "de", "fr", "es", "ru", "pt-BR", "it",
                         "pl", "tr", "uk", "cs", "hu", "th", "vi", "id", "ar", "fa", "he",
                         "nl", "sv", "fi", "da", "no", "ro", "bg", "el", "hi"])
        return codes.sorted()
    }

    private static func normalizeShortcut(_ shortcut: String) -> String {
        let modifiers = ["cmd", "command", "super", "meta", "ctrl", "control", "alt", "option", "opt", "shift"]
        let parts = shortcut.lowercased()
            .split(separator: "+", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        var modifierSet = Set<String>()
        var key = ""
        for part in parts {
            if modifiers.contains(part) {
                let canonical: String
                switch part {
                case "cmd", "command", "super", "meta": canonical = "cmd"
                case "ctrl", "control": canonical = "ctrl"
                case "alt", "option", "opt": canonical = "alt"
                default: canonical = "shift"
                }
                modifierSet.insert(canonical)
            } else {
                key = part
            }
        }
        var ordered: [String] = []
        for modifier in ["ctrl", "alt", "shift", "cmd"] where modifierSet.contains(modifier) {
            ordered.append(modifier)
        }
        if !key.isEmpty { ordered.append(key) }
        return ordered.joined(separator: "+")
    }

    private static func displayName(for command: CommandID) -> String {
        displayName(forRawCommand: command.rawValue)
    }

    private static func displayName(forRawCommand raw: String) -> String {
        var text = raw
        for prefix in ["ID_", "CMD_POPUPMENU_"] where text.hasPrefix(prefix) {
            text.removeFirst(prefix.count)
        }
        return text.split(separator: "_")
            .map { $0.prefix(1).uppercased() + $0.dropFirst().lowercased() }
            .joined(separator: " ")
    }
}