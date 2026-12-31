import AppKit
import SwiftUI
import Testing
@testable import Flayer

/// The pictures of the wide tiles, their walls, and the words of a tile.
@MainActor
@Suite("Wide tiles")
struct RoomTileArtTests {
    typealias C = FlayerContrastTests

    // MARK: Helpers

    private nonisolated static func plain(_ width: Int, _ height: Int, _ colour: CGColor = CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1), stripe: CGRect? = nil) -> CGImage {
        let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        canvas.setFillColor(colour)
        canvas.fill(CGRect(x: 0, y: 0, width: width, height: height))
        if let stripe { canvas.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1)); canvas.fill(stripe) }
        return canvas.makeImage()!
    }

    /// RGBA of a point from the upper left.
    private func pixel(_ image: CGImage, _ x: Int, _ y: Int) -> [Int] {
        var bytes = [UInt8](repeating: 0, count: 4)
        let canvas = CGContext(data: &bytes, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        canvas.draw(image, in: CGRect(x: -x, y: y + 1 - image.height, width: image.width, height: image.height))
        return bytes.map(Int.init)
    }

    private func bytes(_ image: CGImage) -> Data { (image.dataProvider?.data as Data?) ?? Data() }

    private func withFolder(_ run: (URL) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tile-art-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await run(folder)
    }

    private nonisolated final class Count: @unchecked Sendable {
        private let lock = NSLock()
        private var made: [RoomTileArt.Key] = []
        func add(_ key: RoomTileArt.Key) { lock.withLock { made.append(key) } }
        var keys: [RoomTileArt.Key] { lock.withLock { made } }
    }

    // MARK: Walls

    @Test func theWideWallsShareTheWholeRow() {
        struct Row { let width: CGFloat; let still, source: (Int, CGFloat) }
        let rows = [Row(width: 520, still: (2, 229), source: (2, 229)), Row(width: 640, still: (3, 188), source: (2, 289)), Row(width: 700, still: (3, 202), source: (2, 311)),
                    Row(width: 975, still: (4, 217), source: (2, 448)), Row(width: 1180, still: (3, 288), source: (2, 441)), Row(width: 1500, still: (4, 280), source: (3, 381)),
                    Row(width: 1920, still: (5, 304), source: (4, 385))]
        for row in rows {
            let frame = RoomLayout.frame(windowSize: CGSize(width: row.width, height: 760)), still = frame.stillWall(), source = frame.sourceWall()
            #expect(still.columns == row.still.0 && still.width == row.still.1, "\(row.width): \(still)")
            #expect(source.columns == row.source.0 && source.width == row.source.1, "\(row.width): \(source)")
            let used = still.width * CGFloat(still.columns) + frame.pictureGap * CGFloat(still.columns - 1)
            #expect(used <= frame.innerWidth && used > frame.innerWidth - CGFloat(still.columns), "\(row.width): the wall ends on the margin")
        }
    }

    @Test func largerTextMakesFewerAndWiderTilesAndAtLastOneInARow() {
        let wide = RoomLayout.frame(windowSize: CGSize(width: 1180, height: 760)), small = RoomLayout.frame(windowSize: CGSize(width: 520, height: 600))
        #expect(wide.stillWall(textScale: 1.5).columns < wide.stillWall().columns && wide.stillWall(textScale: 1.5).width > wide.stillWall().width)
        #expect(small.stillWall(textScale: 1.5).columns == 1 && small.stillWall(textScale: 1.5).width == small.innerWidth.rounded(.down))
        #expect(small.sourceWall(textScale: 1.5).columns == 1)
        #expect(small.stillWall(textScale: 0.8).columns == small.stillWall().columns, "smaller text does not make smaller tiles")
        for width in stride(from: CGFloat(520), through: 2600, by: 20) {
            #expect(RoomLayout.frame(windowSize: CGSize(width: width, height: 760)).sourceWall().width <= RoomMetrics.sourceTileMaximum, "\(width)")
        }
    }

    // MARK: Composing

    @Test func twoAndThreePostersStandSideBySideWithATransparentGap() throws {
        let red = Self.plain(200, 300), green = Self.plain(200, 300, CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1)), blue = Self.plain(200, 300, CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
        let size = RoomTileArt.size(width: 656)
        #expect(size == CGSize(width: 656, height: 369))
        for posters in [[red, green], [red, green, blue], [red, green, blue, red]] {
            let made = try #require(RoomTileArt.compose(posters: posters, size: size, gap: 4)), count = min(posters.count, 3)
            #expect(made.width == 656 && made.height == 369)
            // One row, read from the left: strip, gap, strip.
            var runs: [(alpha: Int, width: Int)] = []
            for x in 0..<656 {
                let alpha = pixel(made, x, 180)[3]
                if runs.last?.alpha == alpha { runs[runs.count - 1].width += 1 } else { runs.append((alpha, 1)) }
            }
            #expect(runs.map(\.alpha) == (0..<(count * 2 - 1)).map { $0.isMultiple(of: 2) ? 255 : 0 }, "\(runs)")
            #expect(runs.filter { $0.alpha == 0 }.allSatisfy { abs($0.width - 4) <= 1 })
            let strips = runs.filter { $0.alpha == 255 }.map(\.width)
            #expect((strips.max() ?? 0) - (strips.min() ?? 0) <= 1, "\(strips)")
            #expect(pixel(made, 5, 5) == [255, 0, 0, 255] && pixel(made, count == 2 ? 640 : 328, 5) == [0, 255, 0, 255], "in the order given")
            #expect(bytes(made) == bytes(try #require(RoomTileArt.compose(posters: posters, size: size, gap: 4))), "the same twice")
        }
        #expect(RoomTileArt.compose(posters: [], size: size, gap: 4) == nil)
    }

    @Test func aStripKeepsMoreOfThePostersTop() throws {
        // The upper tenth and the lower tenth of the poster are blue. Half a tile shows little more than half of its height.
        let top = Self.plain(200, 300, stripe: CGRect(x: 0, y: 200, width: 200, height: 100)), bottom = Self.plain(200, 300, stripe: CGRect(x: 0, y: 0, width: 200, height: 100))
        let made = try #require(RoomTileArt.compose(posters: [top, bottom], size: CGSize(width: 640, height: 360), gap: 4))
        func blue(_ x: Int) -> Int { (0..<360).filter { pixel(made, x, $0)[2] > 200 }.count }
        #expect(blue(100) > blue(500) + 20, "\(blue(100)) at the top, \(blue(500)) at the bottom")
    }

    @Test func onePosterStandsWholeAtTheRightOnAGroundOfItsOwn() throws {
        let poster = Self.plain(200, 300, stripe: CGRect(x: 180, y: 0, width: 20, height: 300)), size = CGSize(width: 656, height: 369)
        let made = try #require(RoomTileArt.compose(posters: [poster], size: size, gap: 4))
        #expect(made.width == 656 && made.height == 369)
        for x in [0, 200, 400, 655] { for y in [0, 180, 368] { #expect(pixel(made, x, y)[3] >= 254, "no hole at \(x), \(y)") } }
        #expect(pixel(made, 650, 180)[2] > 240 && pixel(made, 600, 180)[0] > 240, "its right edge is the tile's, and it is sharp there")
        #expect(pixel(made, 5, 180)[0] < 190, "further away it is darker")
        // No edge: from one column to the next the light changes only a little.
        let row = (0..<600).map { pixel(made, $0, 180)[0] }
        #expect(zip(row, row.dropFirst()).allSatisfy { abs($0 - $1) <= 4 })
        // A file that is wide itself fills the tile.
        let wide = try #require(RoomTileArt.compose(poster: Self.plain(400, 225), size: size))
        #expect(pixel(wide, 5, 180) == [255, 0, 0, 255] && pixel(wide, 650, 5) == [255, 0, 0, 255])
    }

    @Test func aCoverIsCutToSixteenByNine() {
        #expect(RoomTileArt.crop(cover: Self.plain(640, 360)) == CGRect(x: 0, y: 0, width: 640, height: 360))
        #expect(RoomTileArt.crop(cover: Self.plain(840, 360)) == CGRect(x: 100, y: 0, width: 640, height: 360), "a wide one loses the same at both sides")
        let upright = RoomTileArt.crop(cover: Self.plain(360, 640))
        #expect(upright == CGRect(x: 0, y: 66, width: 360, height: 203), "a tall one keeps its width and loses little at the top")
    }

    // MARK: The store

    @Test func aPictureIsMadeOnceAndSharedByThoseWhoAskTogether() async {
        let count = Count(), art = RoomTileArt { count.add($0); return Self.plain(16, 9) }
        let key = RoomTileArt.Key.poster(path: "a", width: 656)
        #expect(art.cached(key) == nil)
        async let first = art.image(key), second = art.image(key)
        let both = await (first, second)
        #expect(both.0 != nil && both.0 === both.1 && art.cached(key) === both.0)
        #expect(await art.image(.poster(path: "a", width: 656)) === both.0)
        #expect(count.keys == [key])
        _ = await art.image(.collage(paths: ["a", "b"], width: 656))
        _ = await art.image(.collage(paths: ["b", "a"], width: 656))
        #expect(count.keys.count == 3, "another order is another picture")
        art.removeAll()
        #expect(art.cached(key) == nil && art.totalBytes == 0)
    }

    @Test func theOldestGoesWhenThereIsNoRoomAndAFailureIsTriedAgain() async {
        let one = 16 * 9 * 4, count = Count()
        let art = RoomTileArt(byteLimit: one * 2 + one / 2) { count.add($0); return $0 == .still(path: "gone", width: 1) ? nil : Self.plain(16, 9) }
        func key(_ name: String) -> RoomTileArt.Key { .still(path: name, width: 1) }
        for name in ["a", "b"] { _ = await art.image(key(name)) }
        _ = art.cached(key("a"))
        _ = await art.image(key("c"))
        #expect(art.cached(key("a")) != nil && art.cached(key("b")) == nil && art.cached(key("c")) != nil && art.totalBytes == one * 2)
        #expect(await art.image(key("gone")) == nil)
        #expect(await art.image(key("gone")) == nil)
        #expect(count.keys.filter { $0 == key("gone") }.count == 2)
    }

    @Test func whatIsBeingMadeWhenTheHistoryIsClearedIsNotKept() async {
        let begun = DispatchSemaphore(value: 0), go = DispatchSemaphore(value: 0)
        let art = RoomTileArt { _ in begun.signal(); _ = go.wait(timeout: .now() + 10); return Self.plain(16, 9) }
        let key = RoomTileArt.Key.still(path: "a", width: 1), asked = Task { await art.image(key) }
        let started = await Task.detached { Self.wait(begun) }.value
        #expect(started)
        art.removeAll()
        go.signal()
        #expect(await asked.value == nil)
        #expect(art.cached(key) == nil && art.totalBytes == 0)
    }

    @Test func fourAreMadeAtATimeAndWhatNobodyWaitsForIsNotMade() async {
        let begun = Count(), go = DispatchSemaphore(value: 0)
        let art = RoomTileArt { begun.add($0); _ = go.wait(timeout: .now() + 10); return Self.plain(16, 9) }
        func key(_ index: Int) -> RoomTileArt.Key { .still(path: "\(index)", width: 1) }
        func until(_ condition: () -> Bool) async -> Bool {
            for _ in 0..<500 { if condition() { return true }; try? await Task.sleep(for: .milliseconds(10)) }
            return false
        }
        var asked: [Task<NSImage?, Never>] = []
        for index in 0..<6 {
            asked.append(Task { await art.image(key(index)) })
            await Task.yield()
        }
        // Two wait for the last one, and one of them goes.
        let other = Task { await art.image(key(5)) }
        #expect(await until { begun.keys.count == RoomTileArt.atOnce })
        // A fifth is not to begin: nothing delays one that may.
        try? await Task.sleep(for: .milliseconds(150))
        #expect(begun.keys.count == 4 && Set(begun.keys) == Set((0..<4).map(key)), "\(begun.keys)")
        asked[4].cancel(); other.cancel()
        // The cancellations reach the store by one turn of the main actor, which nothing outside of it can see.
        try? await Task.sleep(for: .milliseconds(100))
        for _ in 0..<6 { go.signal() }
        for index in [0, 1, 2, 3, 5] { #expect(await asked[index].value != nil, "\(index)") }
        #expect(!begun.keys.contains(key(4)) && begun.keys.filter { $0 == key(5) }.count == 1, "\(begun.keys)")
        #expect(art.cached(key(4)) == nil)
    }

    private nonisolated static func wait(_ semaphore: DispatchSemaphore) -> Bool { semaphore.wait(timeout: .now() + 10) == .success }

    @Test func aCoverReplacedUnderTheSamePathIsAnotherPictureAndTheOldOneGoes() async throws {
        try await withFolder { folder in
            let art = RoomTileArt(), file = folder.appendingPathComponent("room.jpg")
            func write(_ colour: CGColor, _ date: Double) -> RoomTileArt.Key {
                FlayerRenderTileArt.write(Self.plain(64, 36, colour), to: file, modified: Date(timeIntervalSince1970: date))
                return .cover(path: file.path, modified: Date(timeIntervalSince1970: date), width: 656)
            }
            let old = write(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1), 1000), first = try #require(await art.image(old))
            #expect(first.size == CGSize(width: 64, height: 36), "a small picture is not enlarged")
            #expect(art.latestCover(path: file.path, width: 656) === first)
            let new = write(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1), 2000), second = try #require(await art.image(new))
            #expect(second !== first && art.latestCover(path: file.path, width: 656) === second && art.cached(old) == nil)
            let shown = try #require(second.cgImage(forProposedRect: nil, context: nil, hints: nil))
            #expect(pixel(shown, 30, 18)[2] > 200 && pixel(shown, 30, 18)[0] < 60)
        }
    }

    @Test func theCoversOfARoomThatIsGoneAreForgottenAndNoOtherPicture() async {
        let begun = DispatchSemaphore(value: 0), go = DispatchSemaphore(value: 0)
        let art = RoomTileArt { key in
            if case .cover("slow", _, _) = key { begun.signal(); _ = go.wait(timeout: .now() + 10) }
            return Self.plain(16, 9)
        }
        func cover(_ path: String, _ date: Double = 1000) -> RoomTileArt.Key { .cover(path: path, modified: Date(timeIntervalSince1970: date), width: 656) }
        let still = RoomTileArt.Key.still(path: "a", width: 656)
        for key in [cover("a"), cover("b"), still] { _ = await art.image(key) }
        let asked = Task { await art.image(cover("slow")) }
        #expect(await Task.detached { Self.wait(begun) }.value)
        art.forgetCovers(of: ["a", "slow"])
        go.signal()
        #expect(await asked.value == nil, "what was being made of it is dropped too")
        #expect(art.latestCover(path: "a", width: 656) == nil && art.cached(cover("a")) == nil && art.latestCover(path: "slow", width: 656) == nil)
        #expect(art.latestCover(path: "b", width: 656) != nil && art.cached(still) != nil && art.totalBytes == 2 * 16 * 9 * 4)
        // An older date is no reason to refuse the next one: the path begins anew.
        #expect(await art.image(cover("a", 500)) != nil && art.latestCover(path: "a", width: 656) != nil)
    }

    @Test func picturesAreReadFromTheirFiles() async throws {
        try await withFolder { folder in
            func file(_ name: String, _ width: Int, _ height: Int) -> String { FlayerRenderTileArt.write(Self.plain(width, height), to: folder.appendingPathComponent(name)).path }
            let art = RoomTileArt(), still = file("still.jpg", 1600, 900), poster = file("poster.jpg", 500, 750), tall = file("tall.jpg", 720, 1280)
            #expect(try #require(await art.image(.still(path: still, width: 656))).size == CGSize(width: 656, height: 369))
            #expect(try #require(await art.image(.poster(path: poster, width: 656))).size == CGSize(width: 656, height: 369))
            #expect(try #require(await art.image(.collage(paths: [poster, poster], width: 656))).size == CGSize(width: 656, height: 369))
            let cover = try #require(await art.image(.cover(path: tall, modified: .distantPast, width: 656))).size
            #expect(abs(cover.width - 656) <= 1 && abs(cover.height - 369) <= 1, "\(cover)")
            #expect(await art.image(.still(path: folder.appendingPathComponent("none.jpg").path, width: 656)) == nil)
        }
    }

    @Test func aPosterDrawnWithNothingButItsTitleIsNoPicture() {
        func record(_ source: ArtworkSource, stamp: String, file: String = "a.jpg", waiting: Bool = false) -> ArtworkRecord {
            ArtworkRecord(titleKey: "k", source: source, provider: "", providerID: "", fileName: file, fileSize: 1, width: 2, height: 3, sourceStamp: stamp, fetchedAt: .distantPast,
                          expiresAt: nil, attempts: 0, userLocked: false, lastUsedAt: .distantPast, isPendingRescope: waiting)
        }
        #expect(!RoomTileArt.isPicture(record(.generated, stamp: "x|t")), "only its title")
        #expect(RoomTileArt.isPicture(record(.generated, stamp: "x|f")), "made from a frame of the film")
        #expect(RoomTileArt.isPicture(record(.online, stamp: "")) && RoomTileArt.isPicture(record(.user, stamp: "")))
        #expect(!RoomTileArt.isPicture(record(.miss, stamp: "", file: "")) && !RoomTileArt.isPicture(record(.online, stamp: "", waiting: true)) && !RoomTileArt.isPicture(record(.online, stamp: "", file: "")))
    }

    // MARK: The tile

    /// Many posters carry their title at the foot, where the bar is.
    @Test func theProgressBarEndsBeforeAPosterAndGoesAcrossAnyOtherPicture() throws {
        let picture = NSImage(cgImage: Self.plain(656, 369, CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)), size: CGSize(width: 656, height: 369))
        for width in [CGFloat(188), 230, 288] {
            func end(_ hasPoster: Bool?) throws -> CGFloat {
                let tile = FlayerPosterTile(title: "x", progress: 1, aspect: 16 / 9, pictureContent: AnyView(RoomTilePicture(wanted: .picture(picture), seed: "x", hasPoster: hasPoster) { Color.black }), size: .feature) {}
                let made = try #require(ImageRenderer(content: tile.frame(width: width).flayerFamilyRoot(.room)).cgImage), y = Int(width * 9 / 16) - 10
                return CGFloat((0..<Int(width)).last { pixel(made, $0, y)[0] > 200 } ?? -1)
            }
            let across = try end(false), plain = try end(nil), before = try end(true), poster = width - width * 9 / 16 * 2 / 3
            #expect(abs(across - (width - 9)) <= 2 && plain == across, "\(width): \(across)")
            #expect(before < poster - 4 && before > poster - 14, "\(width): \(before)")
        }
    }

    private func height(_ tile: FlayerPosterTile, scale: CGFloat = 1) -> CGFloat {
        let host = NSHostingView(rootView: tile.frame(width: 200).environment(\.flayerTextScale, scale).flayerFamilyRoot(.room))
        return host.fittingSize.height
    }

    @Test func aTileWithoutTheNewWordsIsAsHighAsBefore() {
        let picture = AnyView(Color.black)
        let plain = height(FlayerPosterTile(title: "晴空物语", caption: "2021", aspect: 16 / 9, pictureContent: picture) {}) // l10n-ignore
        let named = height(FlayerPosterTile(title: "晴空物语", caption: "2021", aspect: 16 / 9, pictureContent: picture, size: .wall, captionLineLimit: 1, footnote: nil, footnoteDot: nil) {}) // l10n-ignore
        #expect(plain == named)
        let feature = height(FlayerPosterTile(title: "晴空物语", caption: "2021", aspect: 16 / 9, pictureContent: picture, size: .feature) {}) // l10n-ignore
        let foot = height(FlayerPosterTile(title: "晴空物语", caption: "2021", aspect: 16 / 9, pictureContent: picture, size: .feature, footnote: "Twitch", footnoteDot: 0x9146FF) {}) // l10n-ignore
        #expect(feature > plain && foot > feature)
        func two(_ caption: String) -> CGFloat {
            height(FlayerPosterTile(title: "晴空物语", caption: caption, aspect: 16 / 9, pictureContent: picture, size: .feature, captionLineLimit: 2) {}) // l10n-ignore
        }
        #expect(two("a") == two("a caption that is certainly longer than one line of two hundred points") && two("a") > feature, "the second line is kept free")
    }
}
