import AppKit

extension FlayerKeyRouting {
    /// Whether a key press leaves the 影视 detail layer: Escape (when no text is being edited and no overlay is open) and ⌘[, while the home
    /// column shows the layer and no media is loaded (during playback ⌘[ keeps its meaning, 减速). The rule is the title page's.
    static func goesBackFromVodDetail(keyCode: UInt16, flags: NSEvent.ModifierFlags, route: HomeRoute, detailOpen: Bool, hasMedia: Bool,
                                      context: FlayerKeyContext) -> Bool {
        guard route == .vod, detailOpen, !hasMedia, !context.overlayActive, !context.drawerOpen, !context.textEditing, !context.markedText else { return false }
        if keyCode == escape { return chordModifiers(flags).isEmpty }
        if keyCode == leftBracket { return chordModifiers(flags) == .command }
        return false
    }
}
