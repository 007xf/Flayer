import AppKit
import QuartzCore

/// Root view of the player window. It paints the canvas behind everything: black while media is loaded (video is letterboxed on black)
/// and the colour of the room otherwise, so that nothing lighter shows before the ground is there. The ground itself is drawn by
/// `RoomStageView`, which lies over the canvas; the canvas changes under it and needs no fade of its own.
@MainActor
final class FlayerCanvasView: NSView {
    /// The canvas colour for each state.
    static func canvasColor(showsMedia: Bool, ink: RoomInk = .empty(dark: true)) -> NSColor {
        showsMedia ? NSColor.black : ink.color
    }

    var showsMedia = false {
        didSet {
            if oldValue != showsMedia { applyColor() }
        }
    }

    /// The colour of the film the room shows.
    var ink = RoomInk.empty(dark: true) {
        didSet { if oldValue != ink { applyColor() } }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The views of the window. Their frames are set here and not by constraints: while the window changes its size only the stage goes with
    /// it. The film's views (the video, the comments, the player's controls) have the size of the arrival from the start, the pages keep
    /// the one they had, and nothing in them is laid out again for a frame of the way.
    struct Layers {
        var film: [NSView] = []
        var stage: NSView?
        var pages: NSView?
    }

    /// The window is on its way and larger than what shows of it (`RoomFlight`): what lies outside is not to be painted.
    var isShaped = false { didSet { if oldValue != isShaped, !isShaped { applyColor() } } }

    var layers = Layers() { didSet { place() } }
    /// Set on the way into the film and back; nil: as large as the window.
    var filmSize: CGSize? { didSet { if oldValue != filmSize { place() } } }
    var pagesSize: CGSize? { didSet { if oldValue != pagesSize { place() } } }

    override func resizeSubviews(withOldSize oldSize: NSSize) { place() }

    /// All of them stand at the window's upper left corner.
    private func place() {
        func put(_ view: NSView, _ size: CGSize?) {
            let size = size ?? bounds.size
            let frame = NSRect(x: 0, y: bounds.height - size.height, width: size.width, height: size.height)
            if view.frame != frame { view.frame = frame }
        }
        for view in layers.film { put(view, filmSize) }
        if let stage = layers.stage { put(stage, nil) }
        if let pages = layers.pages { put(pages, pagesSize) }
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() { applyColor() }

    private func applyColor() {
        let colour = Self.canvasColor(showsMedia: showsMedia, ink: ink)
        layer?.backgroundColor = colour.cgColor
        if !isShaped { window?.backgroundColor = colour }
    }
}
