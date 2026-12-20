import AppKit
import UniformTypeIdentifiers

/// Builds the main menu bar; mirrors the classic command tree
/// (CommandID values) while using native macOS menu conventions.
@MainActor
enum MenuBuilder {
    static func buildMainMenu() -> NSMenu {
        let mainMenu = NSMenu()
        mainMenu.addItem(applicationMenuItem())
        mainMenu.addItem(fileMenuItem())
        mainMenu.addItem(playbackMenuItem())
        mainMenu.addItem(videoMenuItem())
        mainMenu.addItem(audioMenuItem())
        mainMenu.addItem(subtitleMenuItem())
        mainMenu.addItem(viewMenuItem())
        mainMenu.addItem(windowMenuItem())
        mainMenu.addItem(helpMenuItem())
        return mainMenu
    }

    private static func submenu(_ title: String, _ menu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }

    private static func item(_ title: String, _ action: Selector, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        item.target = MenuActions.shared
        return item
    }

    private static func applicationMenuItem() -> NSMenuItem {
        let menu = NSMenu()
        let name = "Flayer"
        menu.addItem(item("About \(name)", #selector(MenuActions.showAbout)))
        menu.addItem(.separator())
        menu.addItem(item("Preferences…", #selector(MenuActions.showPreferences), ","))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Hide \(name)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h"))
        menu.addItem(NSMenuItem(title: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h"))
        menu.items.last?.keyEquivalentModifierMask = [.command, .option]
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit \(name)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        return submenu(name, menu)
    }

    private static func fileMenuItem() -> NSMenuItem {
        let menu = NSMenu()
        menu.addItem(item("Open File…", #selector(MenuActions.openFile), "o"))
        menu.addItem(item("Open URL…", #selector(MenuActions.openURL), "u"))
        menu.addItem(item("Open Folder…", #selector(MenuActions.openFolder), "o", [.command, .shift]))
        let recentMenu = NSMenu(title: "Open Recent")
        recentMenu.delegate = MenuActions.shared.recentFilesDelegate
        let recentItem = NSMenuItem(title: "Open Recent", action: nil, keyEquivalent: "")
        recentItem.submenu = recentMenu
        menu.addItem(recentItem)
        let recentURLMenu = NSMenu(title: "Open Recent URL")
        recentURLMenu.delegate = MenuActions.shared.recentURLsMenuDelegate
        let recentURLItem = NSMenuItem(title: "Open Recent URL", action: nil, keyEquivalent: "")
        recentURLItem.submenu = recentURLMenu
        menu.addItem(recentURLItem)
        menu.addItem(.separator())
        menu.addItem(item("Add File to Playlist…", #selector(MenuActions.addFileToPlaylist)))
        menu.addItem(item("Save Snapshot", #selector(MenuActions.snapshot), "s", [.command, .shift]))
        menu.addItem(.separator())
        menu.addItem(item("Copy Current Item Name", #selector(MenuActions.copyItemName)))
        menu.addItem(item("Copy Current Item Path Name", #selector(MenuActions.copyItemPathName)))
        menu.addItem(item("Copy Current Item Path", #selector(MenuActions.copyItemPath)))
        menu.addItem(.separator())
        menu.addItem(item("Toggle Favorite", #selector(MenuActions.toggleFavorite), "d", [.command]))
        let favoritesMenu = NSMenu(title: "Favorites")
        favoritesMenu.delegate = MenuActions.shared.favoritesMenuDelegate
        let favoritesItem = NSMenuItem(title: "Favorites", action: nil, keyEquivalent: "")
        favoritesItem.submenu = favoritesMenu
        menu.addItem(favoritesItem)
        menu.addItem(item("Open Playlist Storage Folder", #selector(MenuActions.openPlaylistFolder)))
        menu.addItem(.separator())
        menu.addItem(item("Move Current File to Trash", #selector(MenuActions.trashCurrentFile)))
        menu.addItem(.separator())
        menu.addItem(item("Close Media", #selector(MenuActions.closeMedia), "w"))
        return submenu("File", menu)
    }

    static func playbackMenuItem() -> NSMenuItem {
        let menu = NSMenu()
        // The scoped player monitor owns bare Space. A main-menu key equivalent runs for every
        // window, including an editor or a login dialog after the monitor already yielded the key.
        menu.addItem(item("Play / Pause", #selector(MenuActions.playPause)))
        menu.addItem(item("Stop", #selector(MenuActions.stop), "."))
        menu.addItem(.separator())
        menu.addItem(item("Previous", #selector(MenuActions.previous), "[", [.command, .shift]))
        menu.addItem(item("Next", #selector(MenuActions.next), "]", [.command, .shift]))
        menu.addItem(.separator())
        menu.addItem(item("Seek Forward", #selector(MenuActions.seekForward), "right", [.command, .shift]))
        menu.addItem(item("Seek Backward", #selector(MenuActions.seekBackward), "left", [.command, .shift]))
        menu.addItem(.separator())
        let speed = NSMenu()
        for rate in [0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 4.0] {
            let speedItem = MenuActions.makeSpeedItem(rate)
            speed.addItem(speedItem)
        }
        menu.addItem(submenu("Playback Speed", speed))
        let repeatMenu = NSMenu()
        repeatMenu.addItem(item("Off", #selector(MenuActions.repeatNone)))
        repeatMenu.addItem(item("Repeat One", #selector(MenuActions.repeatOne)))
        repeatMenu.addItem(item("Repeat All", #selector(MenuActions.repeatAll)))
        menu.addItem(submenu("Repeat", repeatMenu))
        menu.addItem(item("Shuffle", #selector(MenuActions.toggleShuffle)))
        menu.addItem(.separator())
        menu.addItem(item("Set A-B Repeat Start", #selector(MenuActions.abStart), "a", [.command, .shift]))
        menu.addItem(item("Set A-B Repeat End", #selector(MenuActions.abEnd), "b", [.command, .shift]))
        menu.addItem(item("Move A-B Points -0.1s", #selector(MenuActions.abBack), "[", [.command, .option]))
        menu.addItem(item("Move A-B Points +0.1s", #selector(MenuActions.abForward), "]", [.command, .option]))
        menu.addItem(item("Clear A-B Repeat", #selector(MenuActions.abClear)))
        let bookmarksMenu = NSMenu(title: "Bookmarks")
        bookmarksMenu.delegate = MenuActions.shared.bookmarksMenuDelegate
        let bookmarksItem = NSMenuItem(title: "Bookmarks", action: nil, keyEquivalent: "")
        bookmarksItem.submenu = bookmarksMenu
        menu.addItem(bookmarksItem)
        let chaptersMenu = NSMenu(title: "Chapters")
        chaptersMenu.delegate = MenuActions.shared.chaptersMenuDelegate
        let chaptersItem = NSMenuItem(title: "Chapters", action: nil, keyEquivalent: "")
        chaptersItem.submenu = chaptersMenu
        menu.addItem(chaptersItem)
        return submenu("Playback", menu)
    }

    private static func videoMenuItem() -> NSMenuItem {
        let menu = NSMenu()
        menu.addItem(item("Capture Snapshot", #selector(MenuActions.snapshot), "s", [.command, .shift]))
        menu.addItem(item("Copy Current Frame to Clipboard", #selector(MenuActions.copyFrame), "c", [.command, .shift]))
        menu.addItem(item("Start / Stop Recording", #selector(MenuActions.toggleRecording)))
        menu.addItem(.separator())
        menu.addItem(item("Full Screen", #selector(MenuActions.toggleFullscreen), "f", [.command, .control]))
        menu.addItem(item("Fit to Screen", #selector(MenuActions.fitToScreen)))
        menu.addItem(item("Always on Top", #selector(MenuActions.toggleAlwaysOnTop)))
        menu.addItem(.separator())
        menu.addItem(item("Open Snapshot Folder", #selector(MenuActions.openSnapshotFolder)))
        menu.addItem(item("Set Snapshot Folder…", #selector(MenuActions.setSnapshotFolder)))
        menu.addItem(item("Open Recording Folder", #selector(MenuActions.openRecordingFolder)))
        menu.addItem(item("Set Recording Folder…", #selector(MenuActions.setRecordingFolder)))
        return submenu("Video", menu)
    }

    private static func audioMenuItem() -> NSMenuItem {
        let menu = NSMenu()
        menu.addItem(item("Volume Up", #selector(MenuActions.volumeUp), "up"))
        menu.addItem(item("Volume Down", #selector(MenuActions.volumeDown), "down"))
        menu.addItem(item("Mute", #selector(MenuActions.toggleMute), "m"))
        menu.addItem(.separator())
        menu.addItem(item("Equalizer…", #selector(MenuActions.showPreferences)))
        menu.addItem(.separator())
        menu.addItem(item("Increase Audio Sync (+0.1s)", #selector(MenuActions.audioSyncUp)))
        menu.addItem(item("Decrease Audio Sync (-0.1s)", #selector(MenuActions.audioSyncDown)))
        menu.addItem(item("Reset Audio Sync", #selector(MenuActions.audioSyncReset)))
        let eqMenu = NSMenu()
        for preset in AudioEqualizerPresets.names where preset != "custom" {
            eqMenu.addItem(MenuActions.makeEQItem(preset))
        }
        menu.addItem(submenu("Equalizer Preset", eqMenu))
        menu.addItem(.separator())
        menu.addItem(item("Load External Audio…", #selector(MenuActions.loadExternalAudio)))
        menu.addItem(item("Record Audio (Start/Stop)", #selector(MenuActions.toggleAudioRecording)))
        menu.addItem(item("Open Audio Storage Folder", #selector(MenuActions.openAudioFolder)))
        menu.addItem(item("Set Audio Storage Folder…", #selector(MenuActions.setAudioFolder)))
        return submenu("Audio", menu)
    }

    private static func subtitleMenuItem() -> NSMenuItem {
        let menu = NSMenu()
        menu.addItem(item("Load Subtitle File…", #selector(MenuActions.loadSubtitle)))
        menu.addItem(item("Load Subtitle from URL…", #selector(MenuActions.loadSubtitleURL)))
        menu.addItem(item("Save Subtitles As…", #selector(MenuActions.saveSubtitleAs)))
        menu.addItem(item("Reload Subtitle", #selector(MenuActions.reloadSubtitle)))
        menu.addItem(item("Search Subtitles Online…", #selector(MenuActions.searchSubtitlesOnline)))
        menu.addItem(item("Translate Subtitles…", #selector(MenuActions.translateSubtitles)))
        menu.addItem(item("Subtitle Delay +0.5s", #selector(MenuActions.subtitleDelayPlus)))
        menu.addItem(item("Subtitle Delay -0.5s", #selector(MenuActions.subtitleDelayMinus)))
        menu.addItem(item("Copy Current Subtitle", #selector(MenuActions.copySubtitle)))
        menu.addItem(.separator())
        menu.addItem(item("Subtitle Settings…", #selector(MenuActions.showPreferences)))
        return submenu("Subtitles", menu)
    }

    private static func viewMenuItem() -> NSMenuItem {
        let menu = NSMenu()
        menu.addItem(item("Playback Info…", #selector(MenuActions.showPlayInfo), "i"))
        menu.addItem(item("Toggle Playlist", #selector(MenuActions.togglePlaylist), "p", [.command, .shift]))
        menu.addItem(item("Mini Player", #selector(MenuActions.toggleMiniPlayer)))
        menu.addItem(.separator())
        let themes = NSMenu()
        for (id, title) in AppState.shared.themes.availableThemes.map({ ($0.id, $0.displayName) }) {
            themes.addItem(MenuActions.makeThemeItem(id, title))
        }
        menu.addItem(submenu("Theme", themes))
        menu.addItem(item("Audio Visualizer", #selector(MenuActions.toggleVisualizer)))
        menu.addItem(.separator())
        let hdr = NSMenu()
        for mode in HDRMode.allCases {
            hdr.addItem(MenuActions.makeHDRItem(mode))
        }
        menu.addItem(submenu("HDR Tone Mapping", hdr))
        let threeD = NSMenu()
        for mode in ThreeDMode.allCases {
            threeD.addItem(MenuActions.make3DItem(mode))
        }
        threeD.addItem(.separator())
        for mode in AnaglyphMode.allCases {
            threeD.addItem(MenuActions.makeAnaglyphItem(mode))
        }
        menu.addItem(submenu("3D Video Mode", threeD))
        let spherical = NSMenu()
        for mode in SphericalProjection.allCases {
            spherical.addItem(MenuActions.makeSphericalItem(mode))
        }
        spherical.addItem(.separator())
        let panLeft = item("Pan Left", #selector(MenuActions.panLeft), "left", [.option])
        let panRight = item("Pan Right", #selector(MenuActions.panRight), "right", [.option])
        let panUp = item("Pan Up", #selector(MenuActions.panUp), "up", [.option])
        let panDown = item("Pan Down", #selector(MenuActions.panDown), "down", [.option])
        let zoomIn = item("Zoom In (FOV)", #selector(MenuActions.projectionZoomIn), "+", [.option])
        let zoomOut = item("Zoom Out (FOV)", #selector(MenuActions.projectionZoomOut), "-", [.option])
        for pan in [panLeft, panRight, panUp, panDown, zoomIn, zoomOut] { spherical.addItem(pan) }
        menu.addItem(submenu("Spherical Projection (360/180)", spherical))
        let rendererMenu = NSMenu()
        rendererMenu.addItem(MenuActions.makeRendererItem(id: "metal", title: "Metal effects pipeline (default)"))
        rendererMenu.addItem(MenuActions.makeRendererItem(id: "avfoundation", title: "AVFoundation untouched (no effects)"))
        menu.addItem(submenu("Renderer", rendererMenu))
        menu.addItem(item("Playback Statistics", #selector(MenuActions.toggleStatistics), "i", [.command, .option]))
        menu.addItem(.separator())
        menu.addItem(item("Actual Size", #selector(MenuActions.fitToScreen)))
        return submenu("View", menu)
    }

    private static func windowMenuItem() -> NSMenuItem {
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"))
        menu.addItem(NSMenuItem(title: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Enter Full Screen", action: nil, keyEquivalent: ""))
        return submenu("Window", menu)
    }

    private static func helpMenuItem() -> NSMenuItem {
        let menu = NSMenu()
        menu.addItem(item("Flayer Help", #selector(MenuActions.showAbout), "?", [.command]))
        return submenu("Help", menu)
    }
}

@MainActor
final class MenuActions: NSObject, NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(previous): return app.playlist.canGoPrevious
        case #selector(next): return app.playlist.canGoNext
        default: return true
        }
    }

    static let shared = MenuActions()

    private var app: AppState { AppState.shared }

    let recentFilesDelegate = RecentFilesMenuDelegate()
    let chaptersMenuDelegate = ChaptersMenuDelegate()
    let bookmarksMenuDelegate = BookmarksMenuDelegate()
    let recentURLsMenuDelegate = RecentURLsMenuDelegate()
    let favoritesMenuDelegate = FavoritesMenuDelegate()

    @objc func openFile() { app.openFilePanel() }
    @objc func openRecentFile(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        app.openFiles([url])
    }
    @objc func addFileToPlaylist() { app.openFilePanel(addToPlaylist: true) }
    @objc func openFolder() { app.openFolderPanel() }
    @objc func openURL() { app.openURLPanel() }
    @objc func closeMedia() { app.playback.unload(); app.visualizer.reset(); app.extensions.dispatch(event: "OnCloseMedia", args: []) }
    @objc func snapshot() { app.snapshot() }
    @objc func copyFrame() { app.copyCurrentFrameToClipboard() }
    @objc func copySubtitle() { app.copyCurrentSubtitleToClipboard() }
    @objc func copyItemPath() { app.copyCurrentItemPathToClipboard() }
    @objc func copyItemName() { app.copyCurrentItemNameToClipboard() }
    @objc func copyItemPathName() { app.copyCurrentItemPathNameToClipboard() }
    @objc func playPause() { app.playPause() }
    @objc func stop() { app.stop() }
    @objc func previous() { app.playPrevious() }
    @objc func next() { app.playNext() }
    @objc func seekForward() { app.seek(by: app.settings.settings.playback.seekStepSeconds) }
    @objc func seekBackward() { app.seek(by: -app.settings.settings.playback.seekStepSeconds) }
    @objc func volumeUp() { app.changeVolume(by: 0.05) }
    @objc func volumeDown() { app.changeVolume(by: -0.05) }
    @objc func toggleMute() { app.toggleMute() }
    @objc func toggleFullscreen() { app.toggleFullscreen() }
    @objc func fitToScreen() { app.fitToScreen() }
    @objc func togglePlaylist() { app.togglePlaylist() }
    @objc func toggleMiniPlayer() { app.toggleMiniPlayer() }
    @objc func toggleRecording() { app.toggleRecording() }
    @objc func toggleAlwaysOnTop() {
        app.settings.settings.ui.alwaysOnTop.toggle()
    }
    @objc func toggleShuffle() { app.playlist.shuffleEnabled.toggle() }
    @objc func toggleVisualizer() {
        app.settings.settings.ui.showAudioVisualizer.toggle()
        app.visualizer.isEnabled = app.settings.settings.ui.showAudioVisualizer
        app.osd("Audio visualizer \(app.settings.settings.ui.showAudioVisualizer ? "on" : "off")")
    }
    @objc func repeatNone() { app.playlist.repeatMode = .none }
    @objc func repeatOne() { app.playlist.repeatMode = .one }
    @objc func repeatAll() { app.playlist.repeatMode = .all }
    @objc func subtitleDelayPlus() { app.subtitles.adjustDelay(by: 0.5) }
    @objc func subtitleDelayMinus() { app.subtitles.adjustDelay(by: -0.5) }
    @objc func loadSubtitle() { app.pickSubtitleFile() }
    @objc func searchSubtitlesOnline() { app.searchSubtitlesOnline() }
    @objc func reloadSubtitle() { app.reloadSubtitle() }

    @objc func loadSubtitleURL() {
        let alert = NSAlert()
        alert.messageText = "Load Subtitle from URL"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 420, height: 24))
        field.placeholderString = "https://example.com/subtitle.srt"
        alert.accessoryView = field
        alert.addButton(withTitle: "Load")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        app.loadSubtitleFromURL(field.stringValue)
    }
    @objc func saveSubtitleAs() {
        guard !app.subtitles.cues.isEmpty else { app.osd("No subtitles to save"); return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = ["srt", "vtt", "ass"].compactMap { UniformTypeIdentifiers.UTType(filenameExtension: $0) }
        let base = app.playback.currentSource?.url.deletingPathExtension().lastPathComponent ?? "subtitles"
        panel.nameFieldStringValue = base + ".srt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        app.saveSubtitles(to: url)
    }
    @objc func translateSubtitles() { app.translateCurrentSubtitles() }
    @objc func abStart() { app.setABRepeatStart() }
    @objc func abEnd() { app.setABRepeatEnd() }
    @objc func abClear() { app.clearABRepeat() }
    @objc func abBack() { app.nudgeABRepeat(by: -0.1) }
    @objc func abForward() { app.nudgeABRepeat(by: 0.1) }
    @objc func seekChapter(_ sender: NSMenuItem) {
        guard let seconds = sender.representedObject as? NSNumber else { return }
        app.seek(to: seconds.doubleValue)
    }
    @objc func openRecentURL(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        app.openRecentURL(url)
    }
    @objc func clearRecentURLs() { app.clearRecentURLs() }

    @objc func toggleFavorite() { app.toggleCurrentFavorite() }
    @objc func openFavorite(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        app.openRecentURL(url)
    }
    @objc func openPlaylistFolder() { app.openPlaylistStorageFolder() }
    @objc func toggleAudioRecording() { app.toggleAudioRecording() }
    @objc func trashCurrentFile() { app.trashCurrentFile() }
    @objc func openSnapshotFolder() { app.openStorageFolder(.snapshot) }
    @objc func setSnapshotFolder() { chooseFolder { self.app.setStorageFolder(.snapshot, url: $0) } }
    @objc func openRecordingFolder() { app.openStorageFolder(.recording) }
    @objc func setRecordingFolder() { chooseFolder { self.app.setStorageFolder(.recording, url: $0) } }
    @objc func openAudioFolder() { app.openStorageFolder(.audio) }
    @objc func setAudioFolder() { chooseFolder { self.app.setStorageFolder(.audio, url: $0) } }
    @objc func audioSyncUp() { app.adjustAudioSync(by: 0.1) }
    @objc func audioSyncDown() { app.adjustAudioSync(by: -0.1) }
    @objc func audioSyncReset() { app.resetAudioSync() }
    @objc func selectEqualizerPreset(_ sender: NSMenuItem) {
        guard let preset = sender.representedObject as? String else { return }
        app.settings.settings.audio.equalizerPreset = preset
        app.settings.settings.audio.equalizerBands = AudioEqualizerPresets.bands(for: preset)
        app.osd("Equalizer preset: " + preset)
    }
    @objc func loadExternalAudio() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.audio]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        app.loadExternalAudio(url: url)
    }
    private func chooseFolder(_ completion: @escaping (URL) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        completion(url)
    }
    static func makeEQItem(_ preset: String) -> NSMenuItem {
        let item = NSMenuItem(title: preset.capitalized, action: #selector(MenuActions.selectEqualizerPreset(_:)), keyEquivalent: "")
        item.target = MenuActions.shared
        item.representedObject = preset
        return item
    }

    @objc func addBookmark() { app.addBookmarkAtCurrentTime() }
    @objc func seekBookmark(_ sender: NSMenuItem) {
        guard let seconds = sender.representedObject as? NSNumber else { return }
        let bookmark = app.bookmarksForCurrentMedia().first { abs($0.time - seconds.doubleValue) < 0.01 }
        if let bookmark { app.jumpToBookmark(bookmark) } else { app.seek(to: seconds.doubleValue) }
    }
    @objc func clearBookmarks() { app.removeBookmarksForCurrentMedia() }
    @objc func toggleStatistics() {
        app.settings.settings.ui.showStatisticsOverlay.toggle()
        app.osd("Playback statistics " + (app.settings.settings.ui.showStatisticsOverlay ? "on" : "off"))
    }

    @objc func setRenderer(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        app.setRenderer(id)
    }

    static func makeRendererItem(id: String, title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(MenuActions.setRenderer(_:)), keyEquivalent: "")
        item.target = MenuActions.shared
        item.representedObject = id
        return item
    }

    @objc func clearRecentFiles() { app.library.clearHistory(); app.osd("Recent files cleared") }
    @objc func showPreferences() { app.openSettings() }
    @objc func showPlayInfo() { app.showPlayInfo() }
    @objc func showAbout() { AboutPanel.show() }

    @objc func setSpeed(_ sender: NSMenuItem) {
        guard let rate = sender.representedObject as? NSNumber else { return }
        app.setSpeed(rate.floatValue)
    }

    @objc func setHDRMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = HDRMode(rawValue: raw) else { return }
        app.settings.settings.video.hdrMode = mode
        app.osd("HDR: \(mode.rawValue)")
    }

    @objc func set3DMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = ThreeDMode(rawValue: raw) else { return }
        app.settings.settings.video.threeDMode = mode
        app.osd("3D mode: \(mode.rawValue)")
    }

    @objc func setAnaglyph(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = AnaglyphMode(rawValue: raw) else { return }
        app.settings.settings.video.anaglyphMode = mode
        app.settings.settings.video.threeDMode = app.settings.settings.video.threeDMode == .off ? .auto : app.settings.settings.video.threeDMode
        app.osd("Anaglyph: \(mode.rawValue)")
    }

    @objc func panLeft() { app.panProjection(deltaYaw: -5) }
    @objc func panRight() { app.panProjection(deltaYaw: 5) }
    @objc func panUp() { app.panProjection(deltaPitch: 5) }
    @objc func panDown() { app.panProjection(deltaPitch: -5) }
    @objc func projectionZoomIn() { app.panProjection(deltaFOV: -5) }
    @objc func projectionZoomOut() { app.panProjection(deltaFOV: 5) }

    @objc func setSpherical(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = SphericalProjection(rawValue: raw) else { return }
        app.settings.settings.video.sphericalProjection = mode
        app.osd("Spherical: \(mode.rawValue)")
    }

    static func makeSphericalItem(_ mode: SphericalProjection) -> NSMenuItem {
        let item = NSMenuItem(title: mode.rawValue, action: #selector(MenuActions.setSpherical(_:)), keyEquivalent: "")
        item.target = MenuActions.shared
        item.representedObject = mode.rawValue
        return item
    }

    static func makeHDRItem(_ mode: HDRMode) -> NSMenuItem {
        let item = NSMenuItem(title: mode.rawValue, action: #selector(MenuActions.setHDRMode(_:)), keyEquivalent: "")
        item.target = MenuActions.shared
        item.representedObject = mode.rawValue
        return item
    }

    static func make3DItem(_ mode: ThreeDMode) -> NSMenuItem {
        let item = NSMenuItem(title: mode.rawValue, action: #selector(MenuActions.set3DMode(_:)), keyEquivalent: "")
        item.target = MenuActions.shared
        item.representedObject = mode.rawValue
        return item
    }

    static func makeAnaglyphItem(_ mode: AnaglyphMode) -> NSMenuItem {
        let item = NSMenuItem(title: "Anaglyph: \(mode.rawValue)", action: #selector(MenuActions.setAnaglyph(_:)), keyEquivalent: "")
        item.target = MenuActions.shared
        item.representedObject = mode.rawValue
        return item
    }

    @objc func selectTheme(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        app.setTheme(id)
    }

    static func makeSpeedItem(_ rate: Double) -> NSMenuItem {
        let title = rate == 1.0 ? "Normal" : String(format: "%.2fx", rate)
        let item = NSMenuItem(title: title, action: #selector(MenuActions.setSpeed(_:)), keyEquivalent: "")
        item.target = MenuActions.shared
        item.representedObject = NSNumber(value: rate)
        return item
    }

    static func makeThemeItem(_ id: String, _ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(MenuActions.selectTheme(_:)), keyEquivalent: "")
        item.target = MenuActions.shared
        item.representedObject = id
        return item
    }
}

@MainActor
enum AboutPanel {
    static func show() {
        let alert = NSAlert()
        alert.messageText = "Flayer"
        alert.informativeText = """
        Version \(AppInfo.version) (build \(AppInfo.build))

        A native macOS video player built on libmpv and AVFoundation.
        Independent project; not affiliated with, endorsed by or sponsored by any media-player project, streaming service, platform or company.

        \(AppInfo.copyright)
        No warranty. Licences and acknowledgements: THIRD_PARTY_NOTICES.md, ACKNOWLEDGEMENTS.md.
        """
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}

/// Populates File > Open Recent from the SQLite media library history
///.
@MainActor
final class RecentFilesMenuDelegate: NSObject, NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let recent = AppState.shared.library.recent(limit: 10)
        guard !recent.isEmpty else {
            let empty = NSMenuItem(title: "No Recent Files", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
            return
        }
        for item in recent {
            let entry = NSMenuItem(title: item.title.isEmpty ? item.url.lastPathComponent : item.title,
                                   action: #selector(MenuActions.openRecentFile(_:)),
                                   keyEquivalent: "")
            entry.target = MenuActions.shared
            entry.representedObject = item.url
            menu.addItem(entry)
        }
        menu.addItem(.separator())
        let clear = NSMenuItem(title: "Clear Menu", action: #selector(MenuActions.clearRecentFiles), keyEquivalent: "")
        clear.target = MenuActions.shared
        menu.addItem(clear)
    }
}

/// Populates Playback > Chapters from the current media's chapter metadata.
@MainActor
final class ChaptersMenuDelegate: NSObject, NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let chapters = AppState.shared.playback.metadata.chapters
        guard !chapters.isEmpty else {
            let empty = NSMenuItem(title: "No Chapters", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
            return
        }
        let current = AppState.shared.playback.currentTime
        for chapter in chapters {
            let item = NSMenuItem(title: chapter.title + "  (" + PlayerTime.string(from: chapter.start) + ")",
                                  action: #selector(MenuActions.seekChapter(_:)),
                                  keyEquivalent: "")
            item.target = MenuActions.shared
            item.representedObject = NSNumber(value: chapter.start)
            item.state = (current >= chapter.start && current < chapter.start + max(chapter.duration, 1)) ? .on : .off
            menu.addItem(item)
        }
    }
}

/// Populates Playback > Bookmarks from the media library bookmark table.
@MainActor
final class BookmarksMenuDelegate: NSObject, NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let add = NSMenuItem(title: "Add Bookmark at Current Position",
                             action: #selector(MenuActions.addBookmark), keyEquivalent: "")
        add.target = MenuActions.shared
        menu.addItem(add)
        let bookmarks = AppState.shared.bookmarksForCurrentMedia()
        guard !bookmarks.isEmpty else {
            menu.addItem(.separator())
            let empty = NSMenuItem(title: "No Bookmarks", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
            return
        }
        menu.addItem(.separator())
        for bookmark in bookmarks {
            let item = NSMenuItem(title: bookmark.title + "  (" + PlayerTime.string(from: bookmark.time) + ")",
                                  action: #selector(MenuActions.seekBookmark(_:)), keyEquivalent: "")
            item.target = MenuActions.shared
            item.representedObject = NSNumber(value: bookmark.time)
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let clear = NSMenuItem(title: "Remove All Bookmarks", action: #selector(MenuActions.clearBookmarks), keyEquivalent: "")
        clear.target = MenuActions.shared
        menu.addItem(clear)
    }
}

/// Populates File > Open Recent URL from AppState's remembered stream URLs.
@MainActor
final class RecentURLsMenuDelegate: NSObject, NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let urls = AppState.shared.recentURLs
        guard !urls.isEmpty else {
            let empty = NSMenuItem(title: "No Recent URLs", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
            return
        }
        for url in urls {
            let item = NSMenuItem(title: url.absoluteString, action: #selector(MenuActions.openRecentURL(_:)), keyEquivalent: "")
            item.target = MenuActions.shared
            item.representedObject = url
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let clear = NSMenuItem(title: "Clear URL List", action: #selector(MenuActions.clearRecentURLs), keyEquivalent: "")
        clear.target = MenuActions.shared
        menu.addItem(clear)
    }
}

/// Populates File > Favorites from the media library.
@MainActor
final class FavoritesMenuDelegate: NSObject, NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let items = AppState.shared.library.favoriteItems
        guard !items.isEmpty else {
            let empty = NSMenuItem(title: "No Favorites", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
            return
        }
        for item in items.prefix(15) {
            let entry = NSMenuItem(title: item.title.isEmpty ? item.url.lastPathComponent : item.title,
                                   action: #selector(MenuActions.openFavorite(_:)), keyEquivalent: "")
            entry.target = MenuActions.shared
            entry.representedObject = item.url
            menu.addItem(entry)
        }
    }
}
