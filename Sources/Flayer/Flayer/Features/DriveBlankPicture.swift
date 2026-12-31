import SwiftUI

extension RoomTilePicture where Blank == DriveGeneratedTile {
    /// The blank of a film, a folder or a source: its first letter (or number) as a title card.
    @MainActor init(wanted: Wanted, name: String, first: NSImage? = nil, art: RoomTileArt? = nil, hasPoster: Bool? = nil) {
        self.init(wanted: wanted, seed: name, first: first, art: art ?? .shared, hasPoster: hasPoster) { DriveGeneratedTile(seed: name, label: DriveGeneratedLabel.text(title: name, episode: nil), ghost: true) }
    }
}
