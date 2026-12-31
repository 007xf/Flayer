import AppKit
import SwiftUI
import Testing
@testable import Flayer

/// Samples the shipped SwiftUI views offscreen at one pixel per point, without showing a window or touching preferences.
@MainActor struct SharedUI073PosterTests {
    private struct Raster: Equatable {
        let width: Int
        let height: Int
        let bytes: [UInt8] // RGBA, premultiplied; top row first.

        subscript(_ x: Int, _ y: Int, _ channel: Int) -> Int {
            Int(bytes[(y * width + x) * 4 + channel])
        }

        func differences(from other: Self, inTopRows limit: Int? = nil) -> CGRect? {
            guard width == other.width && height == other.height else { return nil }
            var left = width, right = -1, top = height, bottom = -1
            for y in 0..<min(limit ?? height, height) {
                for x in 0..<width where (0..<4).contains(where: { abs(self[x, y, $0] - other[x, y, $0]) > 8 }) {
                    left = min(left, x); right = max(right, x); top = min(top, y); bottom = y
                }
            }
            guard right >= left else { return nil }
            return CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1)
        }
    }

    private func raster<V: View>(_ content: V, nativeHost: Bool = false) throws -> Raster {
        let content = content
            .environment(\.colorScheme, .light)
            .environment(\.flayerTextScale, 1)
            .environment(\.flayerAccessibility, .init(reduceMotion: true, reduceTransparency: true, increaseContrast: false))
        if nativeHost {
            // Materials and hosted layers need AppKit compositing, not an ImageRenderer export.
            _ = NSApplication.shared
            let host = NSHostingView(rootView: content.background(Color.white))
            let bounds = CGRect(origin: .zero, size: host.fittingSize)
            host.frame = bounds
            let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: .aqua)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            _ = RunLoop.main.run(mode: .default, before: .distantPast)
            host.layoutSubtreeIfNeeded()
            return try withExtendedLifetime(window) {
                let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: rep)
                let cg = try #require(rep.cgImage)
                return try raster(cg, width: Int(bounds.width.rounded()), height: Int(bounds.height.rounded(.up)))
            }
        }
        // Into a plain bitmap: in the first moments of a program two `cgImage`s of one and the same view may differ in the last bit.
        let renderer = ImageRenderer(content: content), space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        renderer.scale = 1
        var made: CGImage?
        renderer.render(rasterizationScale: 1) { size, draw in
            guard let context = CGContext(data: nil, width: Int(size.width.rounded(.up)), height: Int(size.height.rounded(.up)), bitsPerComponent: 8, bytesPerRow: 0,
                                          space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            draw(context)
            made = context.makeImage()
        }
        let image = try #require(made)
        return try raster(image, width: image.width, height: image.height)
    }

    private func raster(_ image: CGImage, width w: Int, height h: Int) throws -> Raster {
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try #require(CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                                 bytesPerRow: w * 4, space: space,
                                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return Raster(width: w, height: h, bytes: bytes)
    }

    @Test func insetDotTrackAndGradientArePaintedOnlyForPositiveProgress() throws {
        func overlay(_ progress: Double?, _ height: CGFloat = 80) throws -> Raster {
            try raster(Color.clear.frame(width: 100, height: height).overlay { FlayerPosterProgress(progress: progress) })
        }
        let blank = try overlay(nil)
        #expect(blank.bytes.allSatisfy { $0 == 0 })
        for value in [0.0, -0.1] { #expect(try overlay(value) == blank) }
        let dot = try overlay(0.0001), half = try overlay(0.5), full = try overlay(1)
        #expect(dot.width == 100 && dot.height == 80)
        // At y=70 the three-point capsule runs from x=8 through x=91 inclusive.
        #expect(dot[9, 70, 0] > 235 && dot[11, 70, 0] < 10, "a tiny positive fraction paints a white dot, not a sliver")
        #expect(half[47, 70, 0] > 235 && half[52, 70, 0] < 10)
        #expect(full[9, 70, 0] > 235 && full[90, 70, 0] > 235 && full[7, 70, 0] < 10 && full[92, 70, 0] < 10)
        #expect(full[30, 68, 0] < 10 && full[30, 72, 0] < 10, "bar height and bottom inset")
        #expect(try overlay(1.1) == full)
        // Undo black-on-black source-over alpha to measure the track separately from the gradient underneath it.
        let under = Double(half[3, 70, 3]) / 255, combined = Double(half[77, 70, 3]) / 255
        #expect(abs((combined - under) / (1 - under) - 0.55) < 0.025)
        #expect(half[50, 51, 3] == 0 && half[50, 58, 3] > 10 && abs(Double(half[50, 79, 3]) / 255 - 0.60) < 0.025)
        let short = try overlay(0.5, 32)
        #expect(short[3, 15, 3] == 0 && short[3, 20, 3] > 10 && short[3, 31, 3] > 138, "only the bottom half of a short thumbnail is shaded")
    }

    @Test func tileMovesOnlyTheVisibleCornerDecorationsOverItsOwnBar() throws {
        func tile(_ progress: Double?, chip: Bool, hover: Bool, finished: Bool = false) throws -> Raster {
            let chipView: ((Bool) -> AnyView)? = chip ? { _ in
                AnyView(Color.green.frame(width: 20, height: 10).flayerPosterCornerPadding(FlayerSpace.sm))
            } : nil
            return try raster(FlayerPosterTile(title: "时轨之门", progress: progress, isFinished: finished, aspect: 1,
                                               playOnHover: hover ? {} : nil, pictureContent: AnyView(Color.black),
                                               pictureChip: chipView, action: {})
                .environment(\.flayerHoverOverride, hover).frame(width: 100))
        }
        let resting = try tile(nil, chip: true, hover: false), raised = try tile(0.5, chip: true, hover: false)
        #expect(raised.height > 100 && resting.width == 100)
        func green(_ image: Raster, _ y: Int) -> Bool { image[14, y, 1] - image[14, y, 0] > 65 }
        #expect(green(resting, 91) && !green(resting, 79), "without a bar the chip keeps its own 8 pt inset")
        #expect(green(raised, 84) && !green(raised, 85) && !green(raised, 89), "the chip ends exactly 15 pt from the bottom")
        #expect(raised[25, 90, 0] > 235 && resting[25, 90, 0] < 120)
        let finished = try tile(0.5, chip: true, hover: false, finished: true)
        #expect(green(finished, 91) && finished[45, 90, 0] < 30, "finished tiles have neither bar nor clearance")
        let plainPlay = try tile(nil, chip: false, hover: true), liftedPlay = try tile(0.5, chip: false, hover: true)
        #expect(plainPlay[23, 88, 0] > 230 && liftedPlay[23, 88, 0] < 30)
        #expect(liftedPlay[23, 83, 0] > 230 && liftedPlay[23, 86, 0] < 30, "hover play ends above the bar with a four-point gap")
    }

    @Test func placeholderIsSanitisedBottomLeadingAndLimitedToThreeLines() throws {
        let chip: (Bool) -> AnyView = { _ in AnyView(Color.gray.frame(width: 28, height: 16)) }
        func tile(_ text: String?, symbol: String = "film", hasChip: Bool = false, progress: Double? = nil,
                  image: NSImage? = nil, blankGround: Bool = false) throws -> Raster {
            let ground = blankGround ? AnyView(Rectangle().fill(FlayerPalette.fillHover)) : nil
            return try raster(FlayerPosterTile(title: "时轨之门", image: image, progress: progress,
                                               placeholderSymbol: symbol, placeholderText: text, aspect: 1,
                                               pictureContent: ground, pictureChip: hasChip ? chip : nil, action: {}).frame(width: 100))
        }
        let one = try tile("时轨之门"), two = try tile("时轨之门 星环战记"), three = try tile("时轨之门 星环战记 晴空物语")
        let long = try tile(Array(repeating: "雾港的回声", count: 12).joined(separator: " "))
        let ground = try tile(nil, blankGround: true)
        let a = try #require(one.differences(from: ground, inTopRows: 100))
        let b = try #require(two.differences(from: ground, inTopRows: 100))
        let c = try #require(three.differences(from: ground, inTopRows: 100))
        let d = try #require(long.differences(from: ground, inTopRows: 100))
        #expect((11...15).contains(Int(a.minX)) && (12...18).contains(100 - Int(a.maxY)), "one line sits at the lower left inside the 12 pt padding: \(a)")
        #expect(b.height > a.height + 6 && c.height > b.height + 6 && abs(d.height - c.height) <= 3)
        #expect(try tile("\u{202E}时轨之门\t星环战记") == two)
        #expect(try tile(" \u{202E}\t ") == tile(nil), "an empty sanitised fallback keeps the symbol")
        #expect(try tile("时轨之门", symbol: "star.fill") == one, "with nonempty text the fallback glyph is gone")
        let art = NSImage(size: NSSize(width: 20, height: 20), flipped: false) { rect in
            NSColor.darkGray.setFill()
            NSBezierPath(rect: rect).fill()
            return true
        }
        #expect(try tile("时轨之门", image: art) == tile("雾港的回声", image: art))
        let glass = NSImage(size: NSSize(width: 20, height: 20), flipped: false) { rect in
            NSColor.darkGray.withAlphaComponent(0.5).setFill()
            NSBezierPath(rect: rect).fill()
            return true
        }
        #expect(try tile(nil, symbol: "star.fill", image: glass) == tile(nil, image: glass), "nothing is drawn under a picture: a page that fades would show it")
        let withChip = try tile("时轨之门", hasChip: true, progress: 0.5)
        let withChipGround = try tile(nil, hasChip: true, progress: 0.5, blankGround: true)
        let raised = try #require(withChip.differences(from: withChipGround, inTopRows: 100))
        #expect(abs(a.maxY - raised.maxY - 31) <= 1, "the real chip's 16 pt plus 15 pt bar clearance moves the text: \(raised)")
    }

    @Test func fallbackTitlePaintDoesNotMoveWhenThePlayButtonAppears() throws {
        let side = 128
        func tile(fallback: Bool, hovering: Bool, progress: Double?, hasChip: Bool) throws -> Raster {
            let chip: ((Bool) -> AnyView)? = hasChip ? { _ in AnyView(VodSourceChip(text: "Local")) } : nil
            // The same isolated ground without the fallback isolates the painted glyphs, not the play button.
            let ground = fallback ? nil : AnyView(Rectangle().fill(FlayerPalette.fillHover))
            return try raster(FlayerPosterTile(title: "时轨之门", progress: progress, placeholderText: fallback ? "雾港的回声" : nil,
                                               aspect: 1, playOnHover: {}, pictureContent: ground, pictureChip: chip, action: {})
                .environment(\.flayerHoverOverride, hovering).frame(width: CGFloat(side)))
        }
        for progress in [Double?.none, .some(0.5)] {
            for chip in [false, true] {
                func titleInk(_ hovering: Bool) throws -> CGRect {
                    let painted = try tile(fallback: true, hovering: hovering, progress: progress, hasChip: chip)
                    let empty = try tile(fallback: false, hovering: hovering, progress: progress, hasChip: chip)
                    return try #require(painted.differences(from: empty, inTopRows: side))
                }
                let resting = try titleInk(false), hovered = try titleInk(true)
                #expect(resting == hovered, "only the play control may appear; fallback ink \(resting) vs \(hovered), progress \(progress ?? 0), chip \(chip)")
                let bottomInset = progress == nil ? FlayerMetrics.posterBadgeInset : FlayerMetrics.posterProgressControlClearance
                let reserved = FlayerMetrics.iconButton + FlayerMetrics.posterBadgeInset + bottomInset
                #expect(hovered.minX >= FlayerSpace.md - 1 && hovered.maxY <= CGFloat(side) - reserved - FlayerSpace.md + 1,
                        "the leading title is painted above the play circle, chip and progress")
            }
        }
    }

    @Test func shippedDriveAndVodCornerDecorationsClearTheBarAndKeepTheirRestInsets() throws {
        let side = 120
        let clearance = Int(FlayerMetrics.posterProgressControlClearance)
        let inset = Int(FlayerSpace.sm)
        let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let ground = try #require(CGContext(data: nil, width: 24, height: 24, bitsPerComponent: 8, bytesPerRow: 0,
                                           space: colorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ground.setFillColor(red: 0.12, green: 0.30, blue: 0.65, alpha: 1)
        ground.fill(CGRect(x: 0, y: 0, width: 24, height: 24))
        let artwork = try #require(ground.makeImage())
        let art = NSImage(cgImage: artwork, size: NSSize(width: 24, height: 24))
        let png = try #require(NSBitmapImageRep(cgImage: artwork).representation(using: .png, properties: [:]))
        let pictureState = DrivePictureState.picture(DrivePicture(kind: .cachedBytesFrame, imageData: png,
                                                                  pixelWidth: 24, pixelHeight: 24, cacheKey: "folder-corner-fixture"))
        let folder = DriveItemData.make(entry: .init(url: URL(fileURLWithPath: "/fixture/folder"), name: "晴空物语",
                                                      kind: .folder, size: nil, modified: nil),
                                        episode: nil, episodeTitle: nil, watch: nil, folder: nil)
        let movie = DriveItemData.make(entry: .init(url: URL(fileURLWithPath: "/fixture/fixture.mkv"), name: "晴空物语.mkv",
                                                     kind: .media, size: nil, modified: nil),
                                       episode: nil, episodeTitle: nil, watch: nil, folder: nil)
        func tile(_ progress: Double?, picture: AnyView, sourceChip: Bool? = nil) throws -> Raster {
            let chip: ((Bool) -> AnyView)? = sourceChip.map { shown in
                { _ in AnyView(VodSourceChip(text: "Local").opacity(shown ? 1 : 0)) }
            }
            return try raster(FlayerPosterTile(title: "星环战记", progress: progress, aspect: 1,
                                               pictureContent: picture, pictureChip: chip, action: {})
                .environment(\.flayerHoverOverride, false).frame(width: CGFloat(side)), nativeHost: true)
        }
        func check(_ name: String, draw: (Double?, Bool) throws -> Raster) throws {
            func ink(_ progress: Double?) throws -> CGRect {
                let decorated = try draw(progress, true), undecorated = try draw(progress, false)
                return try #require(decorated.differences(from: undecorated, inTopRows: side), "\(name) decoration has visible ink")
            }
            let rest = try ink(nil), raised = try ink(0.5)
            #expect((inset...inset + 3).contains(side - Int(rest.maxY)),
                    "\(name) keeps its old 8 pt rest inset (allow for glyph bearings): \(rest)")
            #expect(raised.maxY <= CGFloat(side - clearance),
                    "\(name) paints no decoration into the bottom \(clearance) pt: \(raised)")
            #expect(abs(rest.maxY - raised.maxY - CGFloat(clearance - inset)) <= 1 && abs(rest.minX - raised.minX) <= 1,
                    "\(name) only moves up: \(rest) → \(raised)")
        }
        try check("Drive film glyph") { progress, decorated in
            try tile(progress, picture: AnyView(DriveGeneratedTile(seed: "时轨之门", label: "3", showsFilmGlyph: decorated)))
        }
        try check("Drive folder badge") { progress, decorated in
            // The shipped video picture uses the same clipped fill and opaque art without the folder overlay.
            let picture = DriveItemPicture(item: decorated ? folder : movie, state: pictureState, image: art, seed: folder.title)
            return try tile(progress, picture: AnyView(picture))
        }
        try check("VOD source chip") { progress, decorated in
            // Keep this chip's actual layout in the reference, suppressing only its paint. The ground is a picture, as on a real tile:
            // a plain colour alone on the tile becomes a layer background, and its shade then differs from the drawn one everywhere.
            try tile(progress, picture: AnyView(Image(nsImage: art).resizable()), sourceChip: decorated)
        }
    }

    @Test func cinemaSkeletonCentresBothCaptionBarsUnderItsPicture() throws {
        var frame = RoomLayout.frame(windowSize: CGSize(width: 400, height: 640), sidebarHidden: true)
        frame.posterWidth = 140
        let picture = try raster(CinemaSkeleton(frame: frame, wall: false, first: 200).frame(width: 140, alignment: .leading).clipped())
        // Pick all horizontal runs with the specified widths rather than depending on shelf/hero heights.
        let ink = (0..<picture.height).compactMap { y -> ClosedRange<Int>? in
            let row = (0..<picture.width).filter { picture[$0, y, 3] >= 6 }
            guard let first = row.first, let last = row.last else { return nil }
            return first...last
        }
        for width in [98, 63] {
            #expect(ink.contains { abs($0.count - width) <= 1 && abs($0.lowerBound + $0.upperBound - 139) <= 2 },
                    "a centred \(width) pt bar under a 140 pt picture")
        }
    }

    @Test func theRequestedNoticeActionAloneGetsPrimaryPaint() throws {
        func notice(_ first: Bool? = nil, _ second: Bool? = nil) throws -> Raster {
            func item(_ title: String, _ flag: Bool?) -> FlayerNoticeAction {
                guard let flag else { return FlayerNoticeAction(title: title, action: {}) }
                return FlayerNoticeAction(title: title, isPrimary: flag, action: {})
            }
            return try raster(FlayerInlineNotice(text: "Continue?", actions: [item("Open", first), item("Cancel", second)])
                .frame(width: 650))
        }
        let normal = try notice()
        #expect(try notice(false, false) == normal)
        let left = try #require(try notice(true, false).differences(from: normal))
        let right = try #require(try notice(false, true).differences(from: normal))
        #expect(left.width > 18 && left.height >= 16 && right.width > 18 && left.maxX < right.minX)
    }

    /// The thumbnail subviews are private; this checks their production wiring in addition to the pixel tests above.
    @Test func everyPosterAndPrivateDetailThumbnailWiresProgressBeforeItsOwnClipAndOutline() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/Flayer/Flayer")
        func source(_ path: String) throws -> String { try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8) }
        func order(_ code: String, _ fragments: [String]) throws {
            var rest = code[...]
            for fragment in fragments {
                let hit = try #require(rest.range(of: fragment), "missing or out-of-order poster wiring: \(fragment)")
                rest = rest[hit.upperBound...]
            }
        }
        try order(source("DesignSystem/FlayerSurfaceComponents.swift"), ["private var poster: some View", ".overlayPreferenceValue(FlayerPosterBarFreeKey.self)", ".clipShape(shape)", ".overlay(shape.strokeBorder"])
        try order(source("Chrome/HomeHero.swift"), ["struct HomePosterFace:", "FlayerPosterProgress(progress: finished ? nil : progress)", ".clipShape(shape)", ".overlay(shape.strokeBorder"])
        let detail = try source("Chrome/TitleDetailRows.swift")
        try order(detail, ["private func stillBox(image:", "FlayerPosterProgress(progress: row.progress)",
                           ".clipShape(RoundedRectangle(cornerRadius: FlayerRadius.sm", ".strokeBorder(FlayerPalette.hairline",
                           "private var posterBox:", "let posterShape = RoundedRectangle(cornerRadius: FlayerRadius.xs",
                           "FlayerPosterProgress(progress: row.progress)", ".clipShape(posterShape)", ".overlay(posterShape.strokeBorder",
                           "private struct DriveDetailStillFace:", "FlayerPosterProgress(progress: progress)",
                           ".clipShape(RoundedRectangle(cornerRadius: FlayerRadius.sm", ".strokeBorder(FlayerPalette.hairline"])
        #expect(!detail.contains("HomeProgressBar("), "missing art must not select a separate accent-coloured progress bar")
    }
}
