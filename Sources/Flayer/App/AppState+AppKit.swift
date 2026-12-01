import AppKit
import AVFoundation
import UniformTypeIdentifiers

// AppKit-only conveniences used by the native UI layer. Kept separate from the
// framework-agnostic AppState so the SwiftUI variant can build on Xcode toolchains.
@MainActor
extension AppState {
    public func openFilePanel(addToPlaylist: Bool = false) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.message = addToPlaylist ? "Add media to the playlist" : "Open media"
        guard panel.runModal() == .OK else { return }
        if addToPlaylist {
            playlist.add(contentsOf: panel.urls.map { MediaSource(url: $0) })
        } else {
            openFiles(panel.urls)
        }
    }

    public func openFolderPanel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = "Open folder"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let files = recursiveMediaFiles(in: url)
        if files.isEmpty { osd("No media files found"); return }
        openFiles(files)
    }

    public func openURLPanel() {
        let alert = NSAlert()
        alert.messageText = "Open URL"
        alert.informativeText = "Enter a stream or file URL."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 420, height: 24))
        field.placeholderString = "https://example.com/stream.m3u8"
        alert.accessoryView = field
        alert.addButton(withTitle: "Open")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        openURL(field.stringValue)
    }

    public func pickSubtitleFile() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.plainText] + SubtitleLocator.supportedExtensions.compactMap { UTType(filenameExtension: $0) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        subtitles.load(url: url, for: AVURLAsset(url: playback.currentSource?.url ?? url))
        osd("Subtitle loaded: \(url.lastPathComponent)")
        if settings.settings.subtitles.translateEnabled, !subtitles.cues.isEmpty {
            Task {
                try? await Task.sleep(nanoseconds: 250_000_000)
                translateCurrentSubtitles()
            }
        }
    }

    public func fitToScreen() {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow else { return }
        window.setContentSize(window.screen?.visibleFrame.size ?? window.frame.size)
        window.center()
    }

    public func toggleRecording() {
        if settings.settings.capture.screenCapture {
            if capture.isRecording {
                Task {
                    let url = try? await capture.stopRecording()
                    osd(url.map { "Recording saved: \($0.lastPathComponent)" } ?? "Recording stopped")
                }
            } else {
                do {
                    try capture.startScreenRecording(settings: settings.settings.capture)
                    osd("Screen recording started")
                } catch {
                    osd("Recording failed: \(error.localizedDescription)")
                }
            }
            return
        }
        if capture.isRecording {
            Task {
                let url = try? await capture.stopRecording()
                osd(url.map { "Recording saved: \($0.lastPathComponent)" } ?? "Recording stopped")
            }
        } else {
            do {
                try capture.startRecording(player: playback.player, settings: settings.settings.capture)
                osd("Recording started")
            } catch {
                osd("Recording failed: \(error.localizedDescription)")
            }
        }
    }

    public func toggleAlwaysOnTop() {
        settings.settings.ui.alwaysOnTop.toggle()
        (NSApp.keyWindow ?? NSApp.mainWindow)?.level = settings.settings.ui.alwaysOnTop ? .floating : .normal
    }

    public func selectTheme(_ id: String) {
        settings.settings.ui.themeName = id
        themes.apply(themeNamed: id)
    }

    public func flushAll() {
        savePlaybackPosition()
        settings.flush()
        playlist.flush()
    }

    private func recursiveMediaFiles(in folder: URL) -> [URL] {
        let extensions = Set(["mp4", "mkv", "avi", "mov", "m4v", "webm", "flv", "wmv", "mpg", "mpeg",
                              "ts", "m2ts", "mp3", "flac", "aac", "m4a", "wav", "ogg", "opus", "wma", "ape", "wv", "mpc"])
        guard let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey]) else {
            return []
        }
        var files: [URL] = []
        for case let url as URL in enumerator {
            if extensions.contains(url.pathExtension.lowercased()) { files.append(url) }
        }
        return files.sorted { $0.path < $1.path }
    }
}
