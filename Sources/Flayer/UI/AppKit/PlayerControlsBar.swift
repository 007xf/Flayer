import AppKit
import Combine
import AVFoundation

/// Transport bar: play/pause, seek with buffered range, time, volume, speed,
/// subtitle track selection, snapshot, playlist toggle, settings and full screen.
@MainActor
final class PlayerControlsBar: NSView {
    private weak var app: AppState?
    private var cancellables = Set<AnyCancellable>()

    private let playButton = NSButton()
    private let prevButton = NSButton()
    private let nextButton = NSButton()
    private let stopButton = NSButton()
    private let snapshotButton = NSButton()
    private let playlistButton = NSButton()
    private let fullscreenButton = NSButton()
    private let settingsButton = NSButton()

    private let seekSlider = NSSlider()
    private let markersView: SeekMarkersView
    private let currentTimeLabel = NSTextField(labelWithString: "00:00")
    private let durationLabel = NSTextField(labelWithString: "00:00")
    private let volumeButton = NSButton()
    private let volumeSlider = NSSlider()
    private let speedPopup = NSPopUpButton()
    private let subtitlePopup = NSPopUpButton()
    private let audioPopup = NSPopUpButton()
    private let titleLabel = NSTextField(labelWithString: "")
    private var lastNonZeroVolume: Float = 1

    private let speeds: [Float] = [0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 4.0]

    init(app: AppState) {
        self.app = app
        self.markersView = SeekMarkersView(app: app)
        super.init(frame: .zero)
        wantsLayer = true
        build()
        bind()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func makeButton(_ symbol: String, _ tooltip: String, _ action: Selector) -> NSButton {
        let button = NSButton()
        button.bezelStyle = .texturedRounded
        button.isBordered = false
        button.image = SFIcon.image(symbol, description: tooltip)
        button.imagePosition = .imageOnly
        button.target = self
        button.action = action
        button.toolTip = tooltip
        button.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 30),
            button.heightAnchor.constraint(equalToConstant: 26)
        ])
        return button
    }

    private func build() {
        playButton.bezelStyle = .texturedRounded
        playButton.isBordered = false
        playButton.image = SFIcon.image("play.fill", description: "Play/Pause")
        playButton.imagePosition = .imageOnly
        playButton.target = self
        playButton.action = #selector(togglePlay)
        playButton.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            playButton.widthAnchor.constraint(equalToConstant: 34),
            playButton.heightAnchor.constraint(equalToConstant: 28)
        ])

        prevButton.image = SFIcon.image("backward.end.fill", description: "Previous")
        stopButton.image = SFIcon.image("stop.fill", description: "Stop")
        nextButton.image = SFIcon.image("forward.end.fill", description: "Next")
        prevButton.target = self; prevButton.action = #selector(previous)
        stopButton.target = self; stopButton.action = #selector(stop)
        nextButton.target = self; nextButton.action = #selector(next)
        for button in [prevButton, stopButton, nextButton] {
            button.bezelStyle = .texturedRounded
            button.isBordered = false
            button.imagePosition = .imageOnly
            button.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                button.widthAnchor.constraint(equalToConstant: 28),
                button.heightAnchor.constraint(equalToConstant: 26)
            ])
        }

        seekSlider.minValue = 0
        seekSlider.maxValue = 1
        seekSlider.doubleValue = 0
        seekSlider.isContinuous = true
        seekSlider.target = self
        seekSlider.action = #selector(seekChanged)
        seekSlider.translatesAutoresizingMaskIntoConstraints = false
        seekSlider.setContentHuggingPriority(.defaultLow, for: .horizontal)

        currentTimeLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        durationLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        currentTimeLabel.textColor = .secondaryLabelColor
        durationLabel.textColor = .secondaryLabelColor
        currentTimeLabel.setContentHuggingPriority(.required, for: .horizontal)
        durationLabel.setContentHuggingPriority(.required, for: .horizontal)

        volumeButton.image = SFIcon.image("speaker.wave.2.fill", description: "Mute")
        volumeButton.bezelStyle = .texturedRounded
        volumeButton.isBordered = false
        volumeButton.imagePosition = .imageOnly
        volumeButton.target = self
        volumeButton.action = #selector(toggleMute)
        volumeButton.translatesAutoresizingMaskIntoConstraints = false
        volumeSlider.minValue = 0
        volumeSlider.maxValue = 1
        volumeSlider.doubleValue = 1
        volumeSlider.isContinuous = true
        volumeSlider.target = self
        volumeSlider.action = #selector(volumeChanged)
        volumeSlider.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            volumeSlider.widthAnchor.constraint(equalToConstant: 84)
        ])

        speedPopup.addItems(withTitles: speeds.map { $0 == 1 ? "1x" : String(format: "%gx", $0) })
        speedPopup.target = self
        speedPopup.action = #selector(speedChanged)
        speedPopup.translatesAutoresizingMaskIntoConstraints = false

        audioPopup.addItem(withTitle: "Default Audio")
        audioPopup.target = self
        audioPopup.action = #selector(audioChanged)
        audioPopup.translatesAutoresizingMaskIntoConstraints = false
        audioPopup.isHidden = true

        subtitlePopup.addItem(withTitle: "Subtitle Off")
        subtitlePopup.target = self
        subtitlePopup.action = #selector(subtitleChanged)
        subtitlePopup.translatesAutoresizingMaskIntoConstraints = false
        subtitlePopup.isHidden = true

        snapshotButton.image = SFIcon.image("camera.fill", description: "Snapshot")
        playlistButton.image = SFIcon.image("sidebar.left", description: "Playlist")
        fullscreenButton.image = SFIcon.image("arrow.up.left.and.arrow.down.right", description: "Full Screen")
        settingsButton.image = SFIcon.image("gearshape.fill", description: "Settings")
        snapshotButton.target = self; snapshotButton.action = #selector(snapshot)
        playlistButton.target = self; playlistButton.action = #selector(togglePlaylist)
        fullscreenButton.target = self; fullscreenButton.action = #selector(toggleFullscreen)
        settingsButton.target = self; settingsButton.action = #selector(openSettings)
        for button in [snapshotButton, playlistButton, fullscreenButton, settingsButton] {
            button.bezelStyle = .texturedRounded
            button.isBordered = false
            button.imagePosition = .imageOnly
            button.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                button.widthAnchor.constraint(equalToConstant: 28),
                button.heightAnchor.constraint(equalToConstant: 26)
            ])
        }

        let stack = NSStackView(views: [prevButton, playButton, stopButton, nextButton,
                                        currentTimeLabel, seekSlider, durationLabel,
                                        volumeButton, volumeSlider, speedPopup,
                                        audioPopup, subtitlePopup, snapshotButton, playlistButton,
                                        fullscreenButton, settingsButton])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        markersView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(markersView)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            markersView.leadingAnchor.constraint(equalTo: seekSlider.leadingAnchor),
            markersView.trailingAnchor.constraint(equalTo: seekSlider.trailingAnchor),
            markersView.bottomAnchor.constraint(equalTo: seekSlider.topAnchor, constant: -1),
            markersView.heightAnchor.constraint(equalToConstant: 5)
        ])
    }

    private func bind() {
        guard let app else { return }
        app.playback.$currentTime
            .receive(on: RunLoop.main)
            .sink { [weak self] time in self?.updateTime(time) }
            .store(in: &cancellables)
        app.playback.$duration
            .receive(on: RunLoop.main)
            .sink { [weak self] duration in
                guard let self else { return }
                self.durationLabel.stringValue = PlayerTime.string(from: duration)
                self.seekSlider.isEnabled = duration > 0
            }
            .store(in: &cancellables)
        app.playback.$state
            .receive(on: RunLoop.main)
            .sink { [weak self] state in
                let playing = state.isPlaying
                self?.playButton.image = SFIcon.image(playing ? "pause.fill" : "play.fill", description: "Play/Pause")
            }
            .store(in: &cancellables)
        app.playback.$volume
            .receive(on: RunLoop.main)
            .sink { [weak self] volume in
                self?.volumeSlider.doubleValue = Double(volume)
                if volume > 0 { self?.lastNonZeroVolume = volume }
            }
            .store(in: &cancellables)
        app.playback.$muted
            .receive(on: RunLoop.main)
            .sink { [weak self] muted in
                self?.volumeButton.image = SFIcon.image(muted ? "speaker.slash.fill" : "speaker.wave.2.fill", description: "Mute")
            }
            .store(in: &cancellables)
        app.$availableAudioTracks
            .receive(on: RunLoop.main)
            .sink { [weak self] tracks in
                guard let self else { return }
                self.audioPopup.removeAllItems()
                self.audioPopup.addItem(withTitle: "Default Audio")
                for track in tracks {
                    let label = (track.language.isEmpty ? "Track " + String(track.id + 1) : track.language) + " · " + String(track.channels) + "ch"
                    self.audioPopup.addItem(withTitle: label)
                }
                self.audioPopup.isHidden = tracks.count < 2
            }
            .store(in: &cancellables)
        app.$availableSubtitleTracks
            .receive(on: RunLoop.main)
            .sink { [weak self] tracks in
                guard let self, let app = self.app else { return }
                self.subtitlePopup.removeAllItems()
                self.subtitlePopup.addItem(withTitle: "Subtitle Off")
                for track in tracks {
                    let language = track.language.isEmpty ? "Track \(track.id + 1)" : track.language
                    self.subtitlePopup.addItem(withTitle: language)
                }
                self.subtitlePopup.isHidden = tracks.isEmpty
                if let asset = app.playback.player.currentItem?.asset {
                    _ = asset
                }
            }
            .store(in: &cancellables)
    }

    private func updateTime(_ time: Double) {
        guard let app else { return }
        markersView.needsDisplay = true
        currentTimeLabel.stringValue = PlayerTime.string(from: time)
        if !seekSlider.isEnabled { return }
        if app.playback.duration > 0, NSEvent.pressedMouseButtons == 0 {
            seekSlider.doubleValue = min(1, max(0, time / app.playback.duration))
        }
    }

    @objc private func togglePlay() { app?.playPause() }
    @objc private func previous() { app?.playPrevious() }
    @objc private func next() { app?.playNext() }
    @objc private func stop() { app?.stop() }
    @objc private func snapshot() { app?.snapshot() }
    @objc private func togglePlaylist() { app?.togglePlaylist() }
    @objc private func toggleFullscreen() { app?.toggleFullscreen() }
    @objc private func openSettings() { app?.openSettings() }

    @objc private func seekChanged() {
        guard let app, app.playback.duration > 0 else { return }
        let target = seekSlider.doubleValue * app.playback.duration
        currentTimeLabel.stringValue = PlayerTime.string(from: target)
        if NSEvent.pressedMouseButtons == 0 {
            app.seek(to: target)
        }
    }

    @objc private func volumeChanged() {
        guard let app else { return }
        app.playback.volume = Float(volumeSlider.doubleValue)
        app.playback.muted = volumeSlider.doubleValue == 0
        app.settings.settings.audio.volume = app.playback.volume
    }

    @objc private func toggleMute() {
        guard let app else { return }
        if app.playback.muted || app.playback.volume == 0 {
            app.playback.muted = false
            app.playback.volume = lastNonZeroVolume
        } else {
            app.playback.muted = true
        }
    }

    @objc private func speedChanged() {
        let index = speedPopup.indexOfSelectedItem
        guard index >= 0, index < speeds.count else { return }
        app?.setSpeed(speeds[index])
    }

    @objc private func audioChanged() {
        guard let app else { return }
        let index = audioPopup.indexOfSelectedItem
        if index <= 0 {
            app.selectAudioTrack(nil)
        } else {
            let tracks = app.availableAudioTracks
            let trackIndex = index - 1
            if trackIndex < tracks.count { app.selectAudioTrack(tracks[trackIndex]) }
        }
    }

    @objc private func subtitleChanged() {
        guard let app else { return }
        let index = subtitlePopup.indexOfSelectedItem
        if index <= 0 {
            app.selectSubtitleTrack(nil)
        } else {
            let tracks = app.availableSubtitleTracks
            let trackIndex = index - 1
            if trackIndex < tracks.count { app.selectSubtitleTrack(tracks[trackIndex]) }
        }
    }
}