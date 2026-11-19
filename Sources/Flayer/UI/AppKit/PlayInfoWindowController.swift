import AppKit
import AVFoundation
import Combine
import Metal

/// Playback and system information window.
@MainActor
final class PlayInfoWindowController: NSWindowController {
    private let app: AppState
    private let textView = NSTextView()
    private var cancellables = Set<AnyCancellable>()

    init(app: AppState) {
        self.app = app
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 620),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Playback and System Info"
        window.center()
        window.isReleasedWhenClosed = false
        super.init(window: window)
        buildContent()
        bind()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func buildContent() {
        guard let window else { return }
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.autohidesScrollers = true
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.textContainerInset = NSSize(width: 14, height: 14)
        scroll.documentView = textView
        let root = NSView()
        root.addSubview(scroll)
        window.contentView = root
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: root.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])
        refresh()
    }

    private func bind() {
        app.playback.$metadata
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &cancellables)
        app.playback.$state
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &cancellables)
        app.playback.$currentTime
            .throttle(for: .seconds(1), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &cancellables)
    }

    func refresh() {
        let meta = app.playback.metadata
        let source = app.playback.currentSource
        var lines: [String] = []
        lines.append("Flayer \(AppInfo.version) — Playback and System Info")
        lines.append(String(repeating: "=", count: 72))
        lines.append("")
        lines.append("[File]")
        lines.append("  Title:     \(source?.displayTitle ?? app.playback.mediaTitle)")
        if let url = source?.url { lines.append("  Path:      \(url.path)") }
        lines.append("  Container: \(meta.container.isEmpty ? "unknown" : meta.container)")
        if meta.fileSize > 0 {
            lines.append(String(format: "  Size:      %.2f MB", Double(meta.fileSize) / 1_048_576))
        }
        lines.append("  Duration:  \(PlayerTime.string(from: meta.duration)) (\(String(format: "%.2f", meta.duration)) s)")
        if let url = source?.url, !url.isFileURL {
            lines.append("")
            lines.append("[Network]")
            lines.append("  URL:       \(url.absoluteString)")
            lines.append("  Protocol:  \(url.scheme ?? "?")")
            lines.append("  Live:      \(source?.isLiveStream == true ? "yes" : "no")")
            lines.append("  Buffered:  \(PlayerTime.string(from: app.playback.bufferedTime)) ahead")
            lines.append("  Buffer cfg:\(Int(app.settings.settings.network.bufferSeconds)) s  UA=\(app.settings.settings.network.userAgent.prefix(40))")
        }
        lines.append("")
        lines.append("[Playback state]")
        lines.append("  State:     \(String(describing: app.playback.state))")
        lines.append("  Position:  \(PlayerTime.string(from: app.playback.currentTime))")
        lines.append("  Speed:     \(String(format: "%.2fx", app.playback.rate))")
        lines.append("  Volume:    \(Int(app.playback.volume * 100))%  muted=\(app.playback.muted)")
        lines.append("  Buffered:  \(PlayerTime.string(from: app.playback.bufferedTime))")
        lines.append("  Repeat:    \(app.playback.repeatMode.rawValue)")
        lines.append("")
        lines.append("[Video streams]")
        if meta.videoTracks.isEmpty {
            lines.append("  (none / audio-only media)")
        } else {
            for track in meta.videoTracks {
                lines.append("  #\(track.id)  \(track.codec.isEmpty ? "?" : track.codec)  \(track.width)x\(track.height)  " +
                             String(format: "%.2f fps", track.frameRate) +
                             (track.bitRate > 0 ? String(format: "  %.0f kbps", track.bitRate / 1000) : ""))
            }
        }
        if meta.hdr.isHDR {
            lines.append("  HDR:       transfer=\(meta.hdr.transferFunction.isEmpty ? "?" : meta.hdr.transferFunction)")
            lines.append("             primaries=\(meta.hdr.colorPrimaries.isEmpty ? "?" : meta.hdr.colorPrimaries)")
            if meta.hdr.masteringMaxLuminance > 0 {
                lines.append(String(format: "             mastering %.0f nits (min %.4f)", meta.hdr.masteringMaxLuminance, meta.hdr.masteringMinLuminance))
            }
            if meta.hdr.maxContentLightLevel > 0 {
                lines.append(String(format: "             MaxCLL %.0f / MaxFALL %.0f", meta.hdr.maxContentLightLevel, meta.hdr.maxFrameAverageLightLevel))
            }
            if meta.hdr.isDolbyVision { lines.append("             Dolby Vision") }
            lines.append("  HDR mode:  \(app.settings.settings.video.hdrMode.rawValue) (target \(Int(app.settings.settings.video.hdrTargetNits)) nits)")
        }
        if meta.stereoHint.isEmpty == false {
            lines.append("  3D hint:   \(meta.stereoHint)  (mode: \(app.settings.settings.video.threeDMode.rawValue))")
        }
        if meta.sphericalHint.isEmpty == false {
            lines.append("  Spherical: \(meta.sphericalHint)  (projection: \(app.settings.settings.video.sphericalProjection.rawValue))")
        }
        lines.append("")
        lines.append("[Audio streams]")
        if meta.audioTracks.isEmpty { lines.append("  (none)") }
        for track in meta.audioTracks {
            lines.append("  #\(track.id)  \(track.codec.isEmpty ? "?" : track.codec)  " +
                         "\(track.channels) ch  \(Int(track.sampleRate)) Hz" +
                         (track.bitRate > 0 ? String(format: "  %.0f kbps", track.bitRate / 1000) : ""))
        }
        lines.append("")
        lines.append("[Subtitle streams]")
        if meta.subtitleTracks.isEmpty { lines.append("  (none)") }
        for track in meta.subtitleTracks {
            lines.append("  #\(track.id)  \(track.codec.isEmpty ? "?" : track.codec)  language=\(track.language)")
        }
        lines.append("  External:  \(app.subtitles.externalURL?.lastPathComponent ?? "(none)")  cues=\(app.subtitles.cues.count)")
        if !meta.chapters.isEmpty { lines.append("  Chapters:  \(meta.chapters.count)") }
        lines.append("")
        lines.append("[System]")
        let version = ProcessInfo.processInfo.operatingSystemVersion
        lines.append("  macOS:     \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)")
        lines.append("  CPU cores: \(ProcessInfo.processInfo.processorCount)  memory: \(Int(ProcessInfo.processInfo.physicalMemory / 1_073_741_824)) GB")
        if let device = MTLCreateSystemDefaultDevice() { lines.append("  GPU:       \(device.name)") }
        lines.append("")
        lines.append("[Codecs and modules]")
        lines.append("  Renderer:  AVFoundation + Metal/Core Image")
        let ffmpegPath = app.settings.settings.playback.ffmpegPath
        lines.append("  FFmpeg:    \(FileManager.default.isExecutableFile(atPath: ffmpegPath) ? "available" : "not found")  \(ffmpegPath)")
        lines.append(String(format: "  FFmpeg cache: %.1f MB", FFmpegTranscoder.cacheSizeMB()))
        lines.append("  Effects:   \(app.effects.activeEffects.count) active classic effect ports / \(MetalEffectLibrary.builtins.count) available")
        lines.append("  Visualizer:\(app.visualizer.hasSpectrum ? " spectrum ready (\(app.visualizer.analyzedDuration) s)" : " idle")")
        textView.string = lines.joined(separator: "\n")
    }
}