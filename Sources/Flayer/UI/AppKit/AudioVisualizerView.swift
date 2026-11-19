import AppKit
import Combine

/// Spectrum bars drawn from AudioVisualizerAnalyzer frames. Recovered feature:
/// Classic "Enable visualization for audio tracks" (CVisualizerManager).
@MainActor
final class AudioVisualizerView: NSView {
    private weak var analyzer: AudioVisualizerAnalyzer?
    private var cancellables = Set<AnyCancellable>()
    private var bands: [Float] = Array(repeating: 0, count: AudioVisualizerAnalyzer.bandCount)
    private var peaks: [Float] = Array(repeating: 0, count: AudioVisualizerAnalyzer.bandCount)

    init(analyzer: AudioVisualizerAnalyzer) {
        self.analyzer = analyzer
        super.init(frame: .zero)
        wantsLayer = true
        analyzer.$bands
            .receive(on: RunLoop.main)
            .sink { [weak self] values in
                self?.bands = values
                self?.needsDisplay = true
            }
            .store(in: &cancellables)
        analyzer.$peaks
            .receive(on: RunLoop.main)
            .sink { [weak self] values in
                self?.peaks = values
                self?.needsDisplay = true
            }
            .store(in: &cancellables)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.setFillColor(NSColor.black.withAlphaComponent(0.25).cgColor)
        context.fill(bounds)

        let count = max(1, bands.count)
        let gap: CGFloat = 2
        let barWidth = max(1, (bounds.width - gap * CGFloat(count - 1)) / CGFloat(count))
        let accent = NSColor.controlAccentColor
        let low = accent.withAlphaComponent(0.55)
        let high = accent.blended(withFraction: 0.35, of: .white) ?? accent

        for index in 0..<count {
            let value = CGFloat(max(0, min(1, bands[index] * 3.2)))
            let peak = CGFloat(max(0, min(1, peaks[index] * 3.2)))
            let x = CGFloat(index) * (barWidth + gap)
            let height = max(1, value * bounds.height)
            let rect = CGRect(x: x, y: 0, width: barWidth, height: height)
            let gradient = NSGradient(starting: low, ending: high)
            gradient?.draw(in: rect, angle: 90)
            if peak > 0.02 {
                let peakRect = CGRect(x: x, y: peak * bounds.height - 2, width: barWidth, height: 2)
                NSColor.white.withAlphaComponent(0.85).setFill()
                peakRect.fill()
            }
        }
    }
}
