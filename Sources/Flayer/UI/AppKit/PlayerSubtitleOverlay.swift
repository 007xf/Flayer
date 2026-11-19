import AppKit
import Combine

/// Native subtitle overlay: CoreText-backed attributed text with outline/shadow,
/// positioned per the classic subtitle style settings.
@MainActor
final class PlayerSubtitleOverlay: NSView {
    private let label = NSTextField(labelWithAttributedString: NSAttributedString(string: ""))
    private let rightEyeLabel = NSTextField(labelWithAttributedString: NSAttributedString(string: ""))
    private var cancellables = Set<AnyCancellable>()
    private weak var app: AppState?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        label.alignment = .center
        label.lineBreakMode = .byWordWrapping
        label.maximumNumberOfLines = 4
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 24),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -24),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -24)
        ])
        label.attributedStringValue = NSAttributedString(string: "")

        rightEyeLabel.alignment = .center
        rightEyeLabel.lineBreakMode = .byWordWrapping
        rightEyeLabel.maximumNumberOfLines = 4
        rightEyeLabel.translatesAutoresizingMaskIntoConstraints = false
        rightEyeLabel.isHidden = true
        label.wantsLayer = true
        rightEyeLabel.wantsLayer = true
        addSubview(rightEyeLabel)
        NSLayoutConstraint.activate([
            rightEyeLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            rightEyeLabel.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 24),
            rightEyeLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -24),
            rightEyeLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -24)
        ])
    }

    /// Recovered 3D subtitle mode: left eye text in red, right eye text in cyan,
    /// separated by the configured depth (parallax) in points.
    private func threeDSubtitleSettings() -> (enabled: Bool, depth: CGFloat)? {
        guard let app else { return nil }
        let video = app.settings.settings.video
        let subtitle = app.settings.settings.subtitles
        guard subtitle.threeDSubtitlesEnabled, video.threeDMode != .off else { return nil }
        return (true, CGFloat(subtitle.threeDSubtitleDepth))
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func bind(to app: AppState) {
        self.app = app
        app.$currentSubtitleText
            .receive(on: RunLoop.main)
            .sink { [weak self] text in
                self?.render(text)
            }
            .store(in: &cancellables)
    }

    func render(_ text: String) {
        guard let app, !text.isEmpty else {
            label.attributedStringValue = NSAttributedString(string: "")
            rightEyeLabel.attributedStringValue = NSAttributedString(string: "")
            rightEyeLabel.isHidden = true
            return
        }
        if let threeD = threeDSubtitleSettings() {
            let red = NSColor(srgbRed: 1, green: 0.15, blue: 0.15, alpha: 1)
            let cyan = NSColor(srgbRed: 0, green: 0.95, blue: 1, alpha: 1)
            let left = makeAttributedString(text, color: red, settings: app.settings.settings.subtitles)
            let right = makeAttributedString(text, color: cyan, settings: app.settings.settings.subtitles)
            label.attributedStringValue = left
            rightEyeLabel.attributedStringValue = right
            rightEyeLabel.isHidden = false
            label.layer?.setAffineTransform(CGAffineTransform(translationX: -threeD.depth, y: 0))
            rightEyeLabel.layer?.setAffineTransform(CGAffineTransform(translationX: threeD.depth, y: 0))
            return
        }
        label.layer?.setAffineTransform(.identity)
        rightEyeLabel.isHidden = true
        rightEyeLabel.attributedStringValue = NSAttributedString(string: "")
        let color = NSColor(hex: app.settings.settings.subtitles.primaryColor) ?? .white
        label.attributedStringValue = makeAttributedString(text, color: color, settings: app.settings.settings.subtitles)
    }

    private func makeAttributedString(_ text: String, color: NSColor, settings subtitleSettings: SubtitleSettings) -> NSAttributedString {
        let fontSize = max(12, subtitleSettings.fontSize)
        let font = NSFont(name: subtitleSettings.fontName, size: fontSize) ?? .boldSystemFont(ofSize: fontSize)
        let outline = NSColor(hex: subtitleSettings.outlineColor) ?? .black
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineHeightMultiple = max(0.8, subtitleSettings.lineSpacing)
        let shadow = NSShadow()
        shadow.shadowColor = subtitleSettings.shadow ? NSColor.black.withAlphaComponent(0.75) : .clear
        shadow.shadowBlurRadius = subtitleSettings.shadow ? 3 : 0
        shadow.shadowOffset = NSSize(width: 0, height: -1.5)
        var attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color.withAlphaComponent(subtitleSettings.opacity),
            .paragraphStyle: paragraph,
            .strokeColor: outline,
            .strokeWidth: -max(0, subtitleSettings.outlineWidth) * 0.6,
            .shadow: shadow
        ]
        if subtitleSettings.strokeOnly { attributes[.foregroundColor] = NSColor.clear }
        return NSAttributedString(string: text, attributes: attributes)
    }
}