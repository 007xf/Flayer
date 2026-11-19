import AppKit
import Combine

/// Displays still-image sources (jpg/png/bmp/gif/tiff/heic/webp) in the player area.
@MainActor
final class StillImageView: NSView {
    private let imageView = NSImageView()
    private var cancellables = Set<AnyCancellable>()

    init(app: AppState) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(imageView)
        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: trailingAnchor),
            imageView.topAnchor.constraint(equalTo: topAnchor),
            imageView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        isHidden = true
        app.$stillImage
            .receive(on: RunLoop.main)
            .sink { [weak self] image in
                self?.imageView.image = image
                self?.isHidden = image == nil
            }
            .store(in: &cancellables)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}
