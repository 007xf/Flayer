import SwiftUI

/// What stands in the picture of a wide tile: the picture; until there is an answer a quiet dark ground without letter or spinner; and `blank`
/// when the answer is that there is none. A picture in memory is there in the first frame, one that comes later fades in, and an old one stays
/// until the new one is made. `FlayerPosterTile.pictureContent` takes it.
struct RoomTilePicture<Blank: View>: View {
    enum Wanted: Equatable {
        /// Nobody knows yet whether there is a picture.
        case waiting
        case none
        case art(RoomTileArt.Key)
        /// One that is in memory already and has no file of its own (a frame of the video).
        case picture(NSImage)
    }

    let wanted: Wanted
    /// Tried in this order when the file of `wanted` cannot be read.
    var next: [RoomTileArt.Key] = []
    /// The colour of the dark ground: the thing's own name, as for its blank.
    let seed: String
    /// What may be shown until `wanted` is answered (an older picture of the same thing).
    var first: NSImage?
    var art: RoomTileArt = .shared
    /// Whether the picture has a poster at its right edge, whose foot often holds its title: the tile's progress bar ends before it. nil: as `wanted` says.
    var hasPoster: Bool?
    @ViewBuilder let blank: () -> Blank

    @StateObject private var made = FlayerLocal<(image: NSImage?, failed: Bool)>((nil, false))
    @Environment(\.flayerReduceMotion) private var reduceMotion

    private struct Question: Equatable { let wanted: Wanted, next: [RoomTileArt.Key] }

    private var picture: NSImage? {
        switch wanted {
        case .none: return nil
        case .picture(let image): return image
        case .waiting: return made.value.image ?? first
        case .art(let key): return art.cached(key) ?? (made.value.failed ? nil : made.value.image ?? first)
        }
    }
    @ViewBuilder private var stripEdges: some View {
        if case .art(.collage(let paths, let width)) = wanted { RoomTileStripEdges(count: paths.count, pixelWidth: CGFloat(width)) }
    }
    private var barFree: CGFloat {
        if let hasPoster { return hasPoster ? RoomTileArt.posterShare : 0 }
        if case .art(.poster) = wanted { return isBlank ? 0 : RoomTileArt.posterShare }
        return 0
    }
    private var isBlank: Bool {
        switch wanted {
        case .none: return true
        case .picture: return false
        case .waiting, .art: return made.value.failed
        }
    }

    var body: some View {
        let picture = picture
        ZStack {
            if let picture {
                Color.clear
                    .overlay { Image(nsImage: picture).resizable().aspectRatio(contentMode: .fill) }
                    .clipped()
                    .overlay { stripEdges }
                    .id(ObjectIdentifier(picture))
                    .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
            } else if isBlank {
                blank().transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
            } else {
                RoomTileWaiting(seed: seed)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .preference(key: FlayerPosterBarFreeKey.self, value: barFree)
        .animation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion), value: picture.map(ObjectIdentifier.init))
        .animation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion), value: isBlank)
        .task(id: Question(wanted: wanted, next: next)) {
            guard case .art(let key) = wanted else {
                if wanted == .none { made.value = (nil, false) }
                if case .picture(let image) = wanted { made.value = (image, false) }
                return
            }
            var image = await art.image(key)
            for other in next where image == nil && !Task.isCancelled { image = await art.image(other) }
            guard !Task.isCancelled else { return }
            made.value = (image, image == nil)
        }
    }
}

/// With Increase Contrast every strip of a collage has the edge that a picture has. `pixelWidth`: of the picture the strips were set into.
struct RoomTileStripEdges: View {
    let count: Int
    let pixelWidth: CGFloat
    @Environment(\.flayerIncreaseContrast) private var increaseContrast

    var body: some View {
        if increaseContrast, count > 1, pixelWidth > 0 {
            GeometryReader { proxy in
                HStack(spacing: RoomTileArt.collageGap / pixelWidth * proxy.size.width) {
                    ForEach(0..<min(count, 3), id: \.self) { _ in Rectangle().strokeBorder(RoomPalette.pictureOutline, lineWidth: 1) }
                }
            }
        }
    }
}

/// The dark ground of a tile whose picture is being read.
struct RoomTileWaiting: View {
    let seed: String
    static let light = 0.40

    var body: some View {
        Color.black.overlay(Color(nsColor: DriveGeneratedGround.colors(seed: seed, increasedContrast: false).top).opacity(Self.light))
    }
}
