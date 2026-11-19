import AppKit
import Combine

/// Playback statistics overlay (position, speed, buffer, stream and HDR/renderer info).
@MainActor
final class PlaybackStatsOverlay: NSView {
    private weak var app: AppState?
    private let label = NSTextField(labelWithString: "")
    private var cancellables = Set<AnyCancellable>()

    init(app: AppState) {
        self.app = app
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.45).cgColor
        layer?.cornerRadius = 6
        label.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        label.textColor = .white
        label.maximumNumberOfLines = 4
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4)
        ])
        app.playback.$currentTime
            .throttle(for: .milliseconds(500), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &cancellables)
        app.playback.$state
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &cancellables)
        app.playback.$metadata
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &cancellables)
        refresh()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func refresh() {
        guard let app else { return }
        let playback = app.playback
        let meta = playback.metadata
        let video = meta.videoTracks.first
        let audio = meta.audioTracks.first
        var lines: [String] = []
        let stateText: String
        switch playback.state {
        case .playing: stateText = "PLAY"
        case .paused: stateText = "PAUSE"
        case .loading: stateText = "LOAD"
        case .idle: stateText = "IDLE"
        case .ended: stateText = "END"
        case .failed(let message): stateText = "ERR: " + message.prefix(40)
        }
        lines.append("\(stateText)  \(PlayerTime.string(from: playback.currentTime)) / \(PlayerTime.string(from: playback.duration))  x\(String(format: "%.2f", playback.rate))")
        if let video {
            lines.append("V: \(video.codec.isEmpty ? "?" : video.codec) \(video.width)x\(video.height) @\(String(format: "%.2f", video.frameRate))  \(app.settings.settings.video.renderer)")
        }
        if let audio {
            lines.append("A: \(audio.codec.isEmpty ? "?" : audio.codec) \(audio.channels)ch \(Int(audio.sampleRate))Hz")
        }
        lines.append("buf \(PlayerTime.string(from: playback.bufferedTime))  HDR \(app.settings.settings.video.hdrMode.rawValue)  3D \(app.settings.settings.video.threeDMode.rawValue)")
        label.stringValue = lines.joined(separator: "\n")
        isHidden = !app.settings.settings.ui.showStatisticsOverlay
    }
}
