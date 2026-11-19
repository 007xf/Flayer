import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - Classic context menu
//
// Mirrors the simple context menu of the classic player (CmdIDs:
// ID_BASE_OPEN, CMD_POPUPMENU_OPEN, ID_PLAY_PAUSE, ID_FULLSCREEN, ID_...).
// Entries without a macOS counterpart (broadcast, chat, TV tuner, DVD, device
// capture) are presented disabled instead of being removed.

extension Notification.Name {
    static let playerShowPlayInfo = Notification.Name("Flayer.showPlayInfo")
    static let playerShowAbout = Notification.Name("Flayer.showAbout")
}

@MainActor
enum PlayerContextMenu {
    static func makeMenu(for app: AppState) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        // Open
        let openItem = submenuItem(L("menu.open", "Open"), command: .open)
        let openMenu = NSMenu()
        openMenu.autoenablesItems = false
        openMenu.addItem(item(L("menu.openFile", "Open File(s)…"), command: .open, key: "o") { app.openFilePanel() })
        openMenu.addItem(item(L("menu.openURL", "Open URL…"), command: .openURL, key: "u") { app.openURLPanel() })
        openMenu.addItem(item(L("menu.openFolder", "Open Folder…"), command: .open) { openFolder(app) })
        openMenu.addItem(.separator())
        openMenu.addItem(item(L("menu.loadSubtitle", "Load Subtitle…"), command: .loadSubtitle) { loadSubtitle(app) })
        openMenu.addItem(item(L("menu.reload", "Reopen Current Item"), command: .open) {
            if let source = app.playback.currentSource { app.open(source) }
        })
        openItem.submenu = openMenu
        menu.addItem(openItem)

        menu.addItem(.separator())

        // Transport
        menu.addItem(item(playPauseTitle(app), command: .playPause) { app.playPause() })
        menu.addItem(item(L("cmd.ID_STOP", "Stop"), command: .stop) { app.stop() })
        menu.addItem(item(L("menu.prevFile", "Previous"), command: .prevFile) { app.playPrevious() })
        menu.addItem(item(L("menu.nextFile", "Next"), command: .nextFile) { app.playNext() })
        menu.addItem(item(L("menu.closeMedia", "Close Playback"), command: .closeMedia) { app.handle(.closeMedia) })
        menu.addItem(playSubmenu(app))
        menu.addItem(.separator())

        // View / display
        menu.addItem(item(L("menu.fullscreen", "Full Screen"), command: .fullscreen) { app.toggleFullscreen() })
        menu.addItem(item(L("menu.fitScreen", "Fit Screen"), command: .fullScreenFit) {
            app.settings.settings.video.aspectRatio = .fillScreen
            app.osd(L("osd.fitScreen", "Fit screen"))
        })
        menu.addItem(viewSubmenu(app))
        menu.addItem(aspectSubmenu(app))
        menu.addItem(videoSubmenu(app))
        menu.addItem(.separator())

        menu.addItem(audioSubmenu(app))
        menu.addItem(subtitleSubmenu(app))
        menu.addItem(captureSubmenu(app))
        menu.addItem(toolsSubmenu(app))
        menu.addItem(.separator())

        menu.addItem(item(L("menu.playInfo", "Play Info…"), command: .playInfo) {
            NotificationCenter.default.post(name: .playerShowPlayInfo, object: nil)
        })
        menu.addItem(item(L("menu.options", "Options…"), command: .options) { app.openSettings() })
        menu.addItem(item(L("menu.help", "Help"), command: .homePage) {
            NotificationCenter.default.post(name: .playerShowAbout, object: nil)
        })
        menu.addItem(.separator())
        menu.addItem(item(L("menu.exit", "Exit"), command: .exit) { NSApp.terminate(nil) })
        return menu
    }

    // MARK: Submenus

    private static func playSubmenu(_ app: AppState) -> NSMenuItem {
        let root = submenuItem(L("menu.playback", "Playback"), command: .play)
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(item(L("menu.stepForward", "Next Frame"), command: .seekForward) { app.playback.stepFrame(1) })
        menu.addItem(item(L("menu.stepBackward", "Previous Frame"), command: .seekBackward) { app.playback.stepFrame(-1) })
        menu.addItem(.separator())
        menu.addItem(item(L("menu.chapterNext", "Next Chapter"), command: .nextFile) { app.playback.seek(toBeginningOfChapter: true) })
        menu.addItem(item(L("menu.chapterPrev", "Previous Chapter"), command: .prevFile) { app.playback.seek(toBeginningOfChapter: false) })
        menu.addItem(.separator())
        let speedRoot = submenuItem(L("menu.speed", "Playback Speed"), command: .playSpeedUp)
        let speedMenu = NSMenu()
        speedMenu.autoenablesItems = false
        for speed in [Float(0.25), 0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 3.0, 4.0] {
            let title = speed == 1.0 ? "Normal (1.00x)" : String(format: "%.2fx", speed)
            let entry = item(title, command: .playSpeedUp) { app.setSpeed(speed) }
            if abs(app.playback.rate - speed) < 0.001 { entry.state = .on }
            speedMenu.addItem(entry)
        }
        speedRoot.submenu = speedMenu
        menu.addItem(speedRoot)
        let repeatRoot = submenuItem(L("menu.repeat", "Repeat"), command: .repeatMode)
        let repeatMenu = NSMenu()
        repeatMenu.autoenablesItems = false
        for mode in RepeatMode.allCases {
            let title: String
            switch mode {
            case .none: title = L("playlist.repeatNone", "Repeat: off")
            case .one: title = L("playlist.repeatOne", "Repeat: one")
            case .all: title = L("playlist.repeatAll", "Repeat: all")
            }
            let entry = item(title, command: .repeatMode) { app.playlist.repeatMode = mode }
            if app.playlist.repeatMode == mode { entry.state = .on }
            repeatMenu.addItem(entry)
        }
        repeatMenu.addItem(.separator())
        let shuffle = item(L("playlist.shuffle", "Shuffle"), command: .shuffle) { app.playlist.shuffleEnabled.toggle() }
        shuffle.state = app.playlist.shuffleEnabled ? .on : .off
        repeatMenu.addItem(shuffle)
        repeatRoot.submenu = repeatMenu
        menu.addItem(repeatRoot)
        menu.addItem(.separator())
        let abTitle = app.playback.abRepeat == nil ? L("menu.abRepeat", "A-B Repeat") : L("menu.abRepeatClear", "Clear A-B Repeat")
        menu.addItem(item(abTitle, command: .abRepeat) {
            if app.playback.abRepeat == nil {
                let start = app.playback.currentTime
                app.playback.setABRepeat(start: start, end: min(start + 5, max(app.playback.duration, start + 5)))
                app.osd(L("osd.abStart", "A-B repeat: A set"))
            } else {
                app.playback.clearABRepeat()
                app.osd(L("osd.abClear", "A-B repeat cleared"))
            }
        })
        root.submenu = menu
        return root
    }

    private static func viewSubmenu(_ app: AppState) -> NSMenuItem {
        let root = submenuItem(L("menu.view", "View"), command: .etc)
        let menu = NSMenu()
        menu.autoenablesItems = false
        let playlist = item(L("menu.playlist", "Playlist"), command: .playlistWindow) { app.togglePlaylist() }
        playlist.state = app.isPlaylistVisible ? .on : .off
        menu.addItem(playlist)
        menu.addItem(item(L("menu.miniPlayer", "Mini Player"), command: .controlBox) { app.toggleMiniPlayer() })
        menu.addItem(item(L("menu.controlBox", "Control Panel"), command: .controlBox, enabled: false) {})
        menu.addItem(.separator())
        let alwaysOnTop = item(L("settings.alwaysOnTop", "Always on top"), command: .etc) {
            app.settings.settings.ui.alwaysOnTop.toggle()
        }
        alwaysOnTop.state = app.settings.settings.ui.alwaysOnTop ? .on : .off
        menu.addItem(alwaysOnTop)
        let osd = item(L("settings.osd", "Show OSD"), command: .etc) {
            app.settings.settings.ui.osdEnabled.toggle()
        }
        osd.state = app.settings.settings.ui.osdEnabled ? .on : .off
        menu.addItem(osd)
        menu.addItem(.separator())
        // Skins / themes.
        let skinsRoot = submenuItem(L("menu.skin", "Skins"), command: .skin)
        let skinsMenu = NSMenu()
        skinsMenu.autoenablesItems = false
        for theme in app.themes.availableThemes {
            let entry = item(theme.displayName, command: .skin) { app.setTheme(theme.name) }
            if theme.name == app.themes.current.name { entry.state = .on }
            skinsMenu.addItem(entry)
        }
        skinsMenu.addItem(.separator())
        skinsMenu.addItem(item(L("menu.importSkin", "Import Skin (.dsf)…"), command: .skin) { importSkin(app) })
        skinsMenu.addItem(item(L("menu.openSkinFolder", "Open Skin Folder"), command: .skin) {
            NSWorkspace.shared.open(app.themes.themesDirectory)
        })
        skinsRoot.submenu = skinsMenu
        menu.addItem(skinsRoot)
        root.submenu = menu
        return root
    }

    private static func aspectSubmenu(_ app: AppState) -> NSMenuItem {
        let root = submenuItem(L("menu.aspect", "Aspect Ratio"), command: .aspectRatio)
        let menu = NSMenu()
        menu.autoenablesItems = false
        for mode in AspectRatioMode.allCases {
            let title: String
            switch mode {
            case .original: title = L("aspect.original", "Original")
            case .ratio16x9: title = "16:9"
            case .ratio4x3: title = "4:3"
            case .fillScreen: title = L("aspect.fill", "Fill screen")
            case .custom: title = L("aspect.custom", "Custom")
            }
            let entry = item(title, command: .aspectRatio) { app.settings.settings.video.aspectRatio = mode }
            if app.settings.settings.video.aspectRatio == mode { entry.state = .on }
            menu.addItem(entry)
        }
        menu.addItem(.separator())
        let rotateRoot = submenuItem(L("menu.rotate", "Rotate"), command: .resolution)
        let rotateMenu = NSMenu()
        rotateMenu.autoenablesItems = false
        for degrees in [0, 90, 180, 270] {
            let entry = item(String(degrees) + "°", command: .resolution) {
                app.settings.settings.video.rotate = degrees
            }
            if app.settings.settings.video.rotate == degrees { entry.state = .on }
            rotateMenu.addItem(entry)
        }
        rotateMenu.addItem(.separator())
        rotateMenu.addItem(item(L("menu.flipHorizontal", "Flip horizontally"), command: .resolution) {
            app.settings.settings.video.flipHorizontal.toggle()
        })
        rotateMenu.addItem(item(L("menu.flipVertical", "Flip vertically"), command: .resolution) {
            app.settings.settings.video.flipVertical.toggle()
        })
        rotateRoot.submenu = rotateMenu
        menu.addItem(rotateRoot)
        root.submenu = menu
        return root
    }

    private static func videoSubmenu(_ app: AppState) -> NSMenuItem {
        let root = submenuItem(L("menu.video", "Video"), command: .videoTrack)
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(trackItems(app, tracks: app.availableVideoTracks, kind: .video))
        menu.addItem(.separator())
        let deinterlace = item(L("menu.deinterlace", "Deinterlace"), command: .deinterlace) {
            app.settings.settings.video.deinterlace = app.settings.settings.video.deinterlace == .off ? .auto : .off
        }
        deinterlace.state = app.settings.settings.video.deinterlace == .off ? .off : .on
        menu.addItem(deinterlace)
        menu.addItem(item(L("menu.resetColor", "Reset Color Adjustments"), command: .filters) {
            var video = app.settings.settings.video
            video.brightness = 0
            video.contrast = 1
            video.saturation = 1
            video.hue = 0
            video.gamma = 1
            app.settings.settings.video = video
            app.osd(L("osd.colorReset", "Color adjustments reset"))
        })
        menu.addItem(item(L("menu.filters", "Pixel Shader Filters (Metal)"), command: .filters, enabled: false) {})
        menu.addItem(.separator())
        menu.addItem(item(L("menu.videoSettings", "Video Settings…"), command: .options) {
            app.showSettings = true
            app.openSettings()
        })
        root.submenu = menu
        return root
    }

    private static func audioSubmenu(_ app: AppState) -> NSMenuItem {
        let root = submenuItem(L("menu.audio", "Audio"), command: .audioTrack)
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(trackItems(app, tracks: app.availableAudioTracks, kind: .audio))
        menu.addItem(.separator())
        let mute = item(L("menu.mute", "Mute"), command: .mute) { app.toggleMute() }
        mute.state = app.playback.muted ? .on : .off
        menu.addItem(mute)
        menu.addItem(item(L("menu.volumeUp", "Volume Up"), command: .volumeUp) { app.changeVolume(by: 0.05) })
        menu.addItem(item(L("menu.volumeDown", "Volume Down"), command: .volumeDown) { app.changeVolume(by: -0.05) })
        menu.addItem(.separator())
        let eq = item(L("menu.equalizer", "Equalizer"), command: .audioEqualizer) {
            app.settings.settings.audio.equalizerEnabled.toggle()
        }
        eq.state = app.settings.settings.audio.equalizerEnabled ? .on : .off
        menu.addItem(eq)
        let normalize = item(L("menu.normalize", "Normalize Volume"), command: .normalize) {
            app.settings.settings.audio.normalize.toggle()
        }
        normalize.state = app.settings.settings.audio.normalize ? .on : .off
        menu.addItem(normalize)
        menu.addItem(.separator())
        menu.addItem(item(L("menu.audioSettings", "Audio Settings…"), command: .options) { app.openSettings() })
        root.submenu = menu
        return root
    }

    private static func subtitleSubmenu(_ app: AppState) -> NSMenuItem {
        let root = submenuItem(L("menu.subtitle", "Subtitles"), command: .caption)
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(item(L("menu.loadSubtitle", "Load Subtitle…"), command: .loadSubtitle) { loadSubtitle(app) })
        menu.addItem(item(L("menu.saveSubtitle", "Save Subtitle…"), command: .saveSubtitle, enabled: false) {})
        menu.addItem(trackItems(app, tracks: app.availableSubtitleTracks, kind: .subtitle))
        menu.addItem(.separator())
        menu.addItem(item(L("menu.subtitleDelayPlus", "Subtitle Delay +0.5s"), command: .subtitleDelayPlus) {
            app.subtitles.adjustDelay(by: 0.5)
            app.osd(L("osd.subtitleDelay", "Subtitle delay") + ": +0.5s")
        })
        menu.addItem(item(L("menu.subtitleDelayMinus", "Subtitle Delay -0.5s"), command: .subtitleDelayMinus) {
            app.subtitles.adjustDelay(by: -0.5)
            app.osd(L("osd.subtitleDelay", "Subtitle delay") + ": -0.5s")
        })
        menu.addItem(.separator())
        let disable = item(L("menu.subtitleOff", "Hide Subtitles"), command: .caption) {
            app.selectSubtitleTrack(nil)
        }
        disable.state = app.currentSubtitleText.isEmpty ? .on : .off
        menu.addItem(disable)
        menu.addItem(item(L("menu.subtitleStyle", "Subtitle Style…"), command: .subtitleStyle) { app.openSettings() })
        root.submenu = menu
        return root
    }

    private static func captureSubmenu(_ app: AppState) -> NSMenuItem {
        let root = submenuItem(L("menu.capture", "Capture"), command: .snapshot)
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(item(L("menu.snapshot", "Capture Current Frame"), command: .snapshot) { app.snapshot() })
        menu.addItem(item(L("menu.captureVideo", "Record Video"), command: .capture, enabled: false) {})
        menu.addItem(item(L("menu.captureScreen", "Screen Capture"), command: .capture, enabled: false) {})
        menu.addItem(.separator())
        menu.addItem(item(L("menu.captureSettings", "Capture Settings…"), command: .options) { app.openSettings() })
        root.submenu = menu
        return root
    }

    private static func toolsSubmenu(_ app: AppState) -> NSMenuItem {
        let root = submenuItem(L("menu.tools", "Tools"), command: .etc)
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(item(L("menu.broadcastWindow", "Broadcast Window (not available)"), command: .broadcastList, enabled: false) {})
        menu.addItem(item(L("menu.chatWindow", "Chat Window (not available)"), command: .chat, enabled: false) {})
        menu.addItem(item(L("menu.tv", "TV (WDM/BDA hardware)"), command: .tv, enabled: false) {})
        menu.addItem(item(L("menu.dvd", "DVD/Blu-ray (not available)"), command: .dvd, enabled: false) {})
        menu.addItem(.separator())
        menu.addItem(item(L("menu.extensions", "Extension Manager…"), command: .options) { app.openSettings() })
        menu.addItem(item(L("menu.about", "About Flayer"), command: .about) {
            NotificationCenter.default.post(name: .playerShowAbout, object: nil)
        })
        menu.addItem(item(L("menu.commandLine", "Command Line…"), command: .etc, enabled: false) {})
        root.submenu = menu
        return root
    }

    private static func trackItems(_ app: AppState, tracks: [MediaTrack], kind: PlayerTrackKind) -> NSMenuItem {
        let root = submenuItem(L("menu.tracks", "Tracks"), command: kind == .subtitle ? .caption : (kind == .audio ? .audioTrack : .videoTrack))
        let menu = NSMenu()
        menu.autoenablesItems = false
        if tracks.isEmpty {
            let entry = item(L("tracks.none", "None"), enabled: false) {}
            menu.addItem(entry)
        } else {
            for (index, track) in tracks.enumerated() {
                var title = String(index + 1) + ". "
                title += track.title.isEmpty ? (track.language.isEmpty ? "Track" : track.language) : track.title
                if !track.codec.isEmpty { title += " (" + track.codec + ")" }
                menu.addItem(item(title, enabled: true) {
                    switch kind {
                    case .subtitle:
                        app.selectSubtitleTrack(track)
                    case .audio:
                        _ = MediaTrackSelection.selectAudioTrack(index, in: app.playback)
                    case .video:
                        _ = MediaTrackSelection.selectVideoTrack(index, in: app.playback)
                    }
                })
            }
        }
        root.submenu = menu
        return root
    }

    // MARK: Item helpers

    private static func item(_ title: String, command: CommandID? = nil, enabled: Bool = true,
                             key: String = "", modifiers: NSEvent.ModifierFlags = [],
                             handler: @escaping () -> Void) -> NSMenuItem {
        let entry = BlockMenuItem(title: title, enabled: enabled, handler: handler)
        entry.toolTip = command?.rawValue
        if !key.isEmpty {
            entry.keyEquivalent = key
            entry.keyEquivalentModifierMask = modifiers
        }
        return entry
    }

    private static func submenuItem(_ title: String, command: CommandID? = nil) -> NSMenuItem {
        let entry = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        entry.toolTip = command?.rawValue
        return entry
    }

    private static func playPauseTitle(_ app: AppState) -> String {
        app.playback.state.isPlaying
            ? L("cmd.ID_PLAY_PAUSE", "Play / Pause") + " (" + L("controls.pause", "Pause") + ")"
            : L("cmd.ID_PLAY_PAUSE", "Play / Pause") + " (" + L("controls.play", "Play") + ")"
    }

    // MARK: Actions

    private static func openFolder(_ app: AppState) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let added = app.playlist.addFolder(url: url)
        if let first = added.first {
            app.open(first)
        } else {
            app.osd(L("osd.folderEmpty", "No media files found in folder"))
        }
    }

    private static func loadSubtitle(_ app: AppState) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedFileTypes = ["srt", "ass", "ssa", "vtt", "smi", "sami", "sub", "mpl2", "tmp", "txt"]
        guard panel.runModal() == .OK, let url = panel.url,
              let asset = app.playback.player.currentItem?.asset else { return }
        app.subtitles.load(url: url, for: asset)
        app.osd(L("osd.subtitleLoaded", "Subtitle loaded") + ": " + url.lastPathComponent)
    }

    static func importSkin(_ app: AppState) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        let dsf = UTType(filenameExtension: "dsf")
        panel.allowedContentTypes = [dsf, UTType.zip].compactMap { $0 }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let theme = app.themes.importSkin(at: url)
        if let error = app.themes.lastImportError {
            app.osd(L("osd.skinImportFailed", "Skin import failed") + ": " + error)
        } else {
            app.setTheme(theme.name)
            app.osd(L("osd.skinImported", "Skin imported") + ": " + theme.displayName)
        }
    }
}

private final class BlockMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, enabled: Bool, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(invoke), keyEquivalent: "")
        self.target = self
        self.isEnabled = enabled
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    @objc private func invoke() {
        handler()
    }
}
