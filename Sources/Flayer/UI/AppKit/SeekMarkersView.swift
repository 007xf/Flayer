import AppKit
import Combine

/// Draws chapter / bookmark / A-B repeat markers along the seek bar
///.
@MainActor
final class SeekMarkersView: NSView {
    private weak var app: AppState?
    private var cancellables = Set<AnyCancellable>()

    init(app: AppState) {
        self.app = app
        super.init(frame: .zero)
        wantsLayer = true
        app.playback.$metadata
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.needsDisplay = true }
            .store(in: &cancellables)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let app, bounds.width > 10 else { return }
        let duration = app.playback.duration
        guard duration > 0 else { return }

        func x(for time: Double) -> CGFloat {
            CGFloat(max(0, min(1, time / duration))) * bounds.width
        }

        // A-B repeat range tint.
        if let ab = app.playback.abRepeat {
            let startX = x(for: ab.start)
            let endX = x(for: ab.end)
            NSColor.systemOrange.withAlphaComponent(0.35).setFill()
            CGRect(x: startX, y: bounds.midY - 1, width: max(1, endX - startX), height: 2).fill()
            NSColor.systemOrange.setFill()
            CGRect(x: startX - 1, y: 0, width: 2, height: bounds.height).fill()
            CGRect(x: endX - 1, y: 0, width: 2, height: bounds.height).fill()
        }

        // Chapters.
        NSColor.controlAccentColor.withAlphaComponent(0.75).setFill()
        for chapter in app.playback.metadata.chapters {
            let markerX = x(for: chapter.start)
            CGRect(x: markerX - 1, y: bounds.midY - 2, width: 2, height: 4).fill()
        }

        // Bookmarks (fetched from the library for the current media).
        NSColor.systemYellow.setFill()
        for bookmark in app.bookmarksForCurrentMedia() {
            let markerX = x(for: bookmark.time)
            CGRect(x: markerX - 1.5, y: bounds.midY - 3, width: 3, height: 6).fill()
        }
    }
}
