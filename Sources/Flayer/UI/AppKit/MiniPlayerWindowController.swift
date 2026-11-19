import AppKit
import AVFoundation

/// Compact always-on-top player window (classic mini player equivalent).
@MainActor
final class MiniPlayerWindowController: NSWindowController, NSWindowDelegate {
    private let app: AppState
    private let surface: PlayerSurfaceView
    private var playButton: NSButton?

    init(app: AppState) {
        self.app = app
        self.surface = PlayerSurfaceView(player: app.playback.player)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 320),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Flayer"
        window.level = .floating
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        super.init(window: window)
        window.delegate = self
        buildContent()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func buildContent() {
        guard let window else { return }
        let root = NSView()
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.black.cgColor
        window.contentView = root

        surface.translatesAutoresizingMaskIntoConstraints = false
        surface.onDoubleClick = { [weak self] in
            self?.close()
            self?.app.isMiniPlayer = false
        }
        root.addSubview(surface)

        let play = NSButton()
        play.image = SFIcon.image("playpause.fill", description: "Play/Pause")
        play.bezelStyle = .texturedRounded
        play.translatesAutoresizingMaskIntoConstraints = false
        play.target = self
        play.action = #selector(togglePlay)
        root.addSubview(play)
        playButton = play

        NSLayoutConstraint.activate([
            surface.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            surface.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            surface.topAnchor.constraint(equalTo: root.topAnchor),
            surface.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            play.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            play.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -10),
            play.widthAnchor.constraint(equalToConstant: 34),
            play.heightAnchor.constraint(equalToConstant: 26)
        ])
        window.standardWindowButton(.zoomButton)?.isHidden = true
    }

    @objc private func togglePlay() { app.playPause() }

    func windowWillClose(_ notification: Notification) {
        app.isMiniPlayer = false
    }
}
