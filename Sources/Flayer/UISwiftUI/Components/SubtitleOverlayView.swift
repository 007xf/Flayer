import SwiftUI
import AppKit

// MARK: - Subtitle overlay
//
// AppKit text view so we can render a real outline (NSAttributedString
// strokeWidth), matching the classic subtitle styling options. SwiftUI text has
// no outline support and shadow-only outlines look wrong on bright video.

struct SubtitleOverlayView: NSViewRepresentable {
    let text: String
    let settings: SubtitleSettings
    let fallbackColor: Color

    func makeNSView(context: Context) -> SubtitleTextView {
        SubtitleTextView()
    }

    func updateNSView(_ nsView: SubtitleTextView, context: Context) {
        nsView.apply(text: text, settings: settings)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: SubtitleTextView, context: Context) -> CGSize? {
        let width = proposal.width ?? 640
        return CGSize(width: width, height: SubtitleTextView.measure(text: text, settings: settings, width: width))
    }

    final class SubtitleTextView: NSView {
        private var attributed: NSAttributedString?

        override var isFlipped: Bool { true }
        override var isOpaque: Bool { false }

        func apply(text: String, settings: SubtitleSettings) {
            guard !text.isEmpty else {
                attributed = nil
                needsDisplay = true
                invalidateIntrinsicContentSize()
                return
            }
            attributed = SubtitleTextView.makeAttributed(text: text, settings: settings)
            needsDisplay = true
            invalidateIntrinsicContentSize()
        }

        override func draw(_ dirtyRect: NSRect) {
            guard let attributed else { return }
            let maxWidth = max(bounds.width - 40, 80)
            let rect = attributed.boundingRect(with: NSSize(width: maxWidth, height: .greatestFiniteMagnitude),
                                               options: [.usesLineFragmentOrigin, .usesFontLeading])
            let drawRect = NSRect(x: (bounds.width - rect.width) / 2,
                                  y: 0,
                                  width: min(rect.width, maxWidth),
                                  height: rect.height)
            attributed.draw(with: drawRect, options: [.usesLineFragmentOrigin, .usesFontLeading])
        }

        static func resolveFont(_ settings: SubtitleSettings) -> NSFont {
            if settings.fontName != "system",
               let font = NSFont(name: settings.fontName, size: CGFloat(settings.fontSize)) {
                return font
            }
            return NSFont.systemFont(ofSize: CGFloat(settings.fontSize), weight: .semibold)
        }

        static func makeAttributed(text: String, settings: SubtitleSettings) -> NSAttributedString {
            let font = resolveFont(settings)
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            paragraph.lineSpacing = max(0, CGFloat(settings.lineSpacing - 1.0) * settings.fontSize)
            var attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: NSColor(hexString: settings.primaryColor).withAlphaComponent(settings.opacity),
                .paragraphStyle: paragraph
            ]
            if settings.outlineWidth > 0 {
                let percent = -max(0.5, settings.outlineWidth / settings.fontSize * 100)
                attributes[.strokeWidth] = percent
                attributes[.strokeColor] = NSColor(hexString: settings.outlineColor).withAlphaComponent(settings.opacity)
            }
            if settings.shadow && settings.outlineWidth <= 0 {
                let shadow = NSShadow()
                shadow.shadowColor = NSColor.black.withAlphaComponent(0.75 * settings.opacity)
                shadow.shadowBlurRadius = 3
                shadow.shadowOffset = NSSize(width: 0, height: -1)
                attributes[.shadow] = shadow
            }
            return NSAttributedString(string: text, attributes: attributes)
        }

        static func measure(text: String, settings: SubtitleSettings, width: CGFloat) -> CGFloat {
            guard !text.isEmpty else { return 0 }
            let attributed = makeAttributed(text: text, settings: settings)
            let rect = attributed.boundingRect(with: NSSize(width: max(width - 40, 80), height: .greatestFiniteMagnitude),
                                               options: [.usesLineFragmentOrigin, .usesFontLeading])
            return ceil(rect.height) + 2
        }
    }
}
