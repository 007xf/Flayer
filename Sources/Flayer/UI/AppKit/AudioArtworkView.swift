import AppKit
import Combine

/// Album-art / cover-picture display for audio-only media.
@MainActor
final class AudioArtworkView: NSView {
    private weak var app: AppState?
    private let imageView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private var cancellables = Set<AnyCancellable>()

    init(app: AppState) {
        self.app = app
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor

        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.wantsLayer = true
        imageView.layer?.cornerRadius = 8
        imageView.layer?.masksToBounds = true

        titleLabel.font = .systemFont(ofSize: 22, weight: .semibold)
        titleLabel.textColor = .white
        titleLabel.alignment = .center
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        subtitleLabel.font = .systemFont(ofSize: 14)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.alignment = .center
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false

        addSubview(imageView)
        addSubview(titleLabel)
        addSubview(subtitleLabel)
        NSLayoutConstraint.activate([
            imageView.centerXAnchor.constraint(equalTo: centerXAnchor),
            imageView.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -40),
            imageView.widthAnchor.constraint(lessThanOrEqualToConstant: 320),
            imageView.heightAnchor.constraint(lessThanOrEqualToConstant: 320),
            imageView.widthAnchor.constraint(equalTo: imageView.heightAnchor),
            imageView.widthAnchor.constraint(greaterThanOrEqualToConstant: 48),
            titleLabel.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 20),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -20),
            titleLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            titleLabel.topAnchor.constraint(equalTo: imageView.bottomAnchor, constant: 18),
            subtitleLabel.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 20),
            subtitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -20),
            subtitleLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            subtitleLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 4)
        ])

        bind()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func bind() {
        guard let app else { return }
        app.playback.$metadata
            .receive(on: RunLoop.main)
            .sink { [weak self] metadata in self?.update(metadata) }
            .store(in: &cancellables)
        update(app.playback.metadata)
    }

    private func update(_ metadata: MediaMetadata) {
        let isAudioOnly = metadata.videoTracks.isEmpty && !metadata.audioTracks.isEmpty
        isHidden = !isAudioOnly
        guard isAudioOnly else { return }
        if let data = metadata.artwork, let image = NSImage(data: data) {
            imageView.image = image
            imageView.isHidden = false
        } else {
            imageView.image = nil
            imageView.isHidden = true
        }
        titleLabel.stringValue = metadata.title.isEmpty ? (app?.playback.mediaTitle ?? "") : metadata.title
        let parts = [metadata.artist, metadata.album].filter { !$0.isEmpty }
        subtitleLabel.stringValue = parts.joined(separator: " — ")
    }
}
