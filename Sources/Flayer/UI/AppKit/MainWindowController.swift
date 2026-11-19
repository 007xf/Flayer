import AppKit
import AVFoundation
import Combine

final class PlayerWindow: NSWindow {
    override func cancelOperation(_ sender: Any?) {
        if styleMask.contains(.fullScreen) {
            toggleFullScreen(nil)
        } else {
            super.cancelOperation(sender)
        }
    }
}

/// Main player window: video surface with subtitle/OSD overlays, transport bar and
/// collapsible playlist sidebar. Mirrors the classic window layout.
@MainActor
final class MainWindowController: NSWindowController, NSWindowDelegate {
    private let app: AppState
    private var cancellables = Set<AnyCancellable>()

    private let splitView = NSSplitView()
    private let videoContainer = NSView()
    private let surface: PlayerSurfaceView
    private let subtitleOverlay = PlayerSubtitleOverlay(frame: .zero)
    private let osdOverlay = OSDOverlayView(frame: .zero)
    private let controls: PlayerControlsBar
    private let playlistPanel: PlaylistPanel
    private let visualizerContainer = NSView()
    private let visualizerView: AudioVisualizerView
    private let artworkView: AudioArtworkView
    private let statsOverlay: PlaybackStatsOverlay
    private let stillImageView: StillImageView
    private var visualizerHeightConstraint: NSLayoutConstraint?
    private let controlsHeight: CGFloat = 56
    private let visualizerHeight: CGFloat = 56
    private var miniPlayer: MiniPlayerWindowController?
    private var didSetInitialSize = false

    init(app: AppState) {
        self.app = app
        self.surface = PlayerSurfaceView(player: app.playback.player)
        self.controls = PlayerControlsBar(app: app)
        self.playlistPanel = PlaylistPanel(app: app)
        self.visualizerView = AudioVisualizerView(analyzer: app.visualizer)
        self.artworkView = AudioArtworkView(app: app)
        self.statsOverlay = PlaybackStatsOverlay(app: app)
        self.stillImageView = StillImageView(app: app)
        let window = PlayerWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1180, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Flayer"
        window.minSize = NSSize(width: 640, height: 400)
        window.titlebarAppearsTransparent = true
        window.center()
        super.init(window: window)
        window.delegate = self
        buildContent()
        bind()
        applyTheme()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func buildContent() {
        guard let window else { return }
        let root = PlayerWindowBackgroundView()
        root.wantsLayer = true
        window.contentView = root

        videoContainer.wantsLayer = true
        videoContainer.layer?.backgroundColor = NSColor.black.cgColor
        videoContainer.translatesAutoresizingMaskIntoConstraints = false

        surface.translatesAutoresizingMaskIntoConstraints = false
        subtitleOverlay.translatesAutoresizingMaskIntoConstraints = false
        osdOverlay.translatesAutoresizingMaskIntoConstraints = false
        artworkView.translatesAutoresizingMaskIntoConstraints = false
        videoContainer.addSubview(surface)
        videoContainer.addSubview(artworkView)
        videoContainer.addSubview(subtitleOverlay)
        videoContainer.addSubview(osdOverlay)
        statsOverlay.translatesAutoresizingMaskIntoConstraints = false
        videoContainer.addSubview(statsOverlay)
        stillImageView.translatesAutoresizingMaskIntoConstraints = false
        videoContainer.addSubview(stillImageView)

        NSLayoutConstraint.activate([
            surface.leadingAnchor.constraint(equalTo: videoContainer.leadingAnchor),
            surface.trailingAnchor.constraint(equalTo: videoContainer.trailingAnchor),
            surface.topAnchor.constraint(equalTo: videoContainer.topAnchor),
            surface.bottomAnchor.constraint(equalTo: videoContainer.bottomAnchor),
            subtitleOverlay.leadingAnchor.constraint(equalTo: videoContainer.leadingAnchor),
            subtitleOverlay.trailingAnchor.constraint(equalTo: videoContainer.trailingAnchor),
            subtitleOverlay.topAnchor.constraint(equalTo: videoContainer.topAnchor),
            subtitleOverlay.bottomAnchor.constraint(equalTo: videoContainer.bottomAnchor),
            osdOverlay.leadingAnchor.constraint(equalTo: videoContainer.leadingAnchor),
            osdOverlay.trailingAnchor.constraint(equalTo: videoContainer.trailingAnchor),
            osdOverlay.topAnchor.constraint(equalTo: videoContainer.topAnchor),
            osdOverlay.bottomAnchor.constraint(equalTo: videoContainer.bottomAnchor),
            artworkView.leadingAnchor.constraint(equalTo: videoContainer.leadingAnchor),
            artworkView.trailingAnchor.constraint(equalTo: videoContainer.trailingAnchor),
            artworkView.topAnchor.constraint(equalTo: videoContainer.topAnchor),
            artworkView.bottomAnchor.constraint(equalTo: videoContainer.bottomAnchor),
            stillImageView.leadingAnchor.constraint(equalTo: videoContainer.leadingAnchor),
            stillImageView.trailingAnchor.constraint(equalTo: videoContainer.trailingAnchor),
            stillImageView.topAnchor.constraint(equalTo: videoContainer.topAnchor),
            stillImageView.bottomAnchor.constraint(equalTo: videoContainer.bottomAnchor),
            statsOverlay.leadingAnchor.constraint(equalTo: videoContainer.leadingAnchor, constant: 12),
            statsOverlay.topAnchor.constraint(equalTo: videoContainer.topAnchor, constant: 12),
            statsOverlay.widthAnchor.constraint(lessThanOrEqualToConstant: 380)
        ])

        splitView.isVertical = true
        splitView.dividerStyle = .thin
        splitView.translatesAutoresizingMaskIntoConstraints = false
        splitView.addArrangedSubview(videoContainer)
        splitView.addArrangedSubview(playlistPanel)
        playlistPanel.translatesAutoresizingMaskIntoConstraints = false

        controls.translatesAutoresizingMaskIntoConstraints = false

        visualizerContainer.translatesAutoresizingMaskIntoConstraints = false
        visualizerContainer.wantsLayer = true
        visualizerView.translatesAutoresizingMaskIntoConstraints = false
        visualizerContainer.addSubview(visualizerView)
        NSLayoutConstraint.activate([
            visualizerView.leadingAnchor.constraint(equalTo: visualizerContainer.leadingAnchor, constant: 8),
            visualizerView.trailingAnchor.constraint(equalTo: visualizerContainer.trailingAnchor, constant: -8),
            visualizerView.topAnchor.constraint(equalTo: visualizerContainer.topAnchor, constant: 2),
            visualizerView.bottomAnchor.constraint(equalTo: visualizerContainer.bottomAnchor, constant: -2)
        ])

        root.addSubview(splitView)
        root.addSubview(visualizerContainer)
        root.addSubview(controls)
        let ui = app.settings.settings.ui
        let initialShow = ui.showAudioVisualizer
        visualizerContainer.isHidden = !initialShow

        let visualizerHeightConstraint = visualizerContainer.heightAnchor.constraint(equalToConstant: initialShow ? visualizerHeight : 0)
        self.visualizerHeightConstraint = visualizerHeightConstraint

        NSLayoutConstraint.activate([
            splitView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            splitView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            splitView.topAnchor.constraint(equalTo: root.topAnchor),
            splitView.bottomAnchor.constraint(equalTo: visualizerContainer.topAnchor),
            visualizerContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            visualizerContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            visualizerContainer.bottomAnchor.constraint(equalTo: controls.topAnchor),
            visualizerHeightConstraint,
            controls.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            controls.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            controls.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            controls.heightAnchor.constraint(equalToConstant: controlsHeight),
            playlistPanel.widthAnchor.constraint(greaterThanOrEqualToConstant: 220),
            playlistPanel.widthAnchor.constraint(lessThanOrEqualToConstant: 460)
        ])

        splitView.setHoldingPriority(.defaultHigh, forSubviewAt: 1)

        surface.onDoubleClick = { [weak self] in self?.app.toggleFullscreen() }
        surface.onPan = { [weak self] dx, dy in
            guard let self, self.app.settings.settings.video.sphericalProjection != .off else { return }
            self.app.panProjection(deltaYaw: Double(dx) * 0.2,
                                   deltaPitch: Double(dy) * 0.2,
                                   silent: true)
        }
        subtitleOverlay.bind(to: app)
        osdOverlay.bind(to: app)
        playlistPanel.isHidden = !app.isPlaylistVisible
    }

    private func bind() {
        app.$isPlaylistVisible
            .receive(on: RunLoop.main)
            .sink { [weak self] visible in
                self?.playlistPanel.isHidden = !visible
            }
            .store(in: &cancellables)

        app.$isMiniPlayer
            .receive(on: RunLoop.main)
            .sink { [weak self] mini in
                self?.toggleMiniPlayer(mini)
            }
            .store(in: &cancellables)

        app.playback.$mediaTitle
            .receive(on: RunLoop.main)
            .sink { [weak self] title in
                self?.window?.title = title.isEmpty ? "Flayer" : "\(title) - Flayer"
            }
            .store(in: &cancellables)

        app.themes.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.applyTheme() }
            .store(in: &cancellables)

        app.settings.$settings
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateVisualizerVisibility() }
            .store(in: &cancellables)
        app.visualizer.$hasSpectrum
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateVisualizerVisibility() }
            .store(in: &cancellables)
        app.settings.$settings
            .receive(on: RunLoop.main)
            .sink { [weak self] settings in
                self?.statsOverlay.isHidden = !settings.ui.showStatisticsOverlay
            }
            .store(in: &cancellables)
        statsOverlay.isHidden = !app.settings.settings.ui.showStatisticsOverlay
        updateVisualizerVisibility()
    }

    private func updateVisualizerVisibility() {
        let enabled = app.settings.settings.ui.showAudioVisualizer
        let show = enabled
        visualizerContainer.isHidden = !show
        visualizerHeightConstraint?.constant = show ? visualizerHeight : 0
        visualizerContainer.layer?.backgroundColor = app.themes.current.controlColor.withAlphaComponent(0.7).cgColor
    }

    private func toggleMiniPlayer(_ enabled: Bool) {
        if enabled {
            if miniPlayer == nil { miniPlayer = MiniPlayerWindowController(app: app) }
            window?.orderOut(nil)
            miniPlayer?.showWindow(nil)
            miniPlayer?.window?.makeKeyAndOrderFront(nil)
        } else {
            miniPlayer?.close()
            miniPlayer = nil
            window?.makeKeyAndOrderFront(nil)
        }
    }

    private func applyTheme() {
        let theme = app.themes.current
        window?.backgroundColor = theme.backgroundColor
        (window?.contentView as? PlayerWindowBackgroundView)?.backgroundColor = theme.backgroundColor
        controls.layer?.backgroundColor = theme.controlColor.cgColor
    }

    // MARK: NSWindowDelegate

    func windowDidEnterFullScreen(_ notification: Notification) {
        app.isFullscreen = true
        app.isPlaylistVisible = false
        window?.titlebarAppearsTransparent = true
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        app.isFullscreen = false
        app.isPlaylistVisible = app.settings.settings.ui.playlistVisible
        window?.titlebarAppearsTransparent = true
    }

    func windowWillClose(_ notification: Notification) {
        if miniPlayer == nil, !app.isMiniPlayer {
            NSApp.terminate(nil)
        }
    }
}

final class PlayerWindowBackgroundView: NSView {
    var backgroundColor: NSColor = Theme.fallback.backgroundColor {
        didSet { layer?.backgroundColor = backgroundColor.cgColor }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = backgroundColor.cgColor
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}