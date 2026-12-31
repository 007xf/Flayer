import AppKit
import Testing
@testable import Flayer

/// Pictures in the test's hand: what is in memory, and a stream it feeds.
@MainActor
private final class FakePictures: RoomPictureProviding {
    var memory: [String: RoomStagePicture] = [:]
    private var streams: [String: AsyncStream<RoomStagePicture?>.Continuation] = [:]
    private(set) var ended: [String] = []

    func cached(_ subject: RoomSubject) -> RoomStagePicture? { memory[subject.id] }
    func updates(for subject: RoomSubject) -> AsyncStream<RoomStagePicture?> {
        AsyncStream { continuation in
            streams[subject.id] = continuation
            continuation.onTermination = { [weak self] _ in Task { @MainActor in self?.ended.append(subject.id) } }
        }
    }
    func send(_ picture: RoomStagePicture?, to id: String) { streams[id]?.yield(picture) }
}

/// Counts what is made; the ground carries the width of the picture so that a test can tell which one it was.
private final class CountingMaker: @unchecked Sendable {
    private let lock = NSLock()
    private var widths: [Int] = []
    var made: [Int] { lock.withLock { widths } }
    func make(_ image: CGImage?, _ kind: RoomPicture, _ geometry: RoomGeometry) -> RoomGround? {
        lock.withLock { widths.append(image?.width ?? 0) }
        guard let pixel = RoomStageTests.bitmap(2, 2) else { return nil }
        return RoomGround(soft: pixel, clear: pixel, ink: RoomInk(hue: CGFloat(image?.width ?? 0) / 1000, saturation: 0.5, dark: geometry.dark), geometry: geometry, kind: kind)
    }
}

@Suite("What the room shows", .serialized)
@MainActor struct RoomStageTests {
    nonisolated static func bitmap(_ width: Int, _ height: Int) -> CGImage? {
        CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
    }

    private static func picture(_ width: Int, _ height: Int) throws -> RoomStagePicture { RoomStagePicture(try #require(bitmap(width, height))) }

    @MainActor private struct Rig {
        let stage: RoomStage, pictures = FakePictures(), maker = CountingMaker(), folder: URL
        init(sized: Bool = true) {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-room-" + UUID().uuidString)
            stage = RoomStage(archive: RoomGroundArchive(folder: folder))
            stage.provider = pictures
            let maker = maker
            stage.maker = { maker.make($0, $1, $2) }
            if sized { stage.setGeometry(RoomGeometry(size: CGSize(width: 1180, height: 760), contentX: 216)) }
        }
        func film(_ id: String) -> RoomSubject { RoomSubject(id: id, source: .pictures(still: nil, poster: NSImage())) }
    }

    /// Lets the streams' readers and the makers run until the condition holds.
    private func until(_ condition: () -> Bool, _ rig: Rig) async {
        for _ in 0..<2000 where !condition() { await Task.yield(); await rig.stage.settle() }
    }

    @Test func aBetterPictureReplacesThePosterAndNeverTheOtherWayRound() async throws {
        let rig = Rig()
        rig.pictures.memory["a"] = try Self.picture(200, 300)
        rig.stage.show(rig.film("a"))
        await until({ rig.stage.ground?.kind == .poster }, rig)
        #expect(rig.stage.still == nil, "a poster is not pushed into the film")
        rig.pictures.send(try Self.picture(640, 360), to: "a")
        await until({ rig.stage.ground?.kind == .still }, rig)
        #expect(rig.stage.still?.width == 640)
        rig.pictures.send(try Self.picture(220, 330), to: "a")
        for _ in 0..<50 { await Task.yield() }
        await rig.stage.settle()
        #expect(rig.stage.still?.width == 640 && rig.stage.ground?.kind == .still)
    }

    @Test func filmsPassedOnTheWayAreNotMade() async throws {
        let rig = Rig()
        await rig.stage.settle()
        for (id, width) in [("a", 400), ("b", 500), ("c", 600), ("d", 700)] {
            rig.pictures.memory[id] = try Self.picture(width, 200)
            rig.stage.show(rig.film(id))
        }
        await until({ rig.stage.ground?.kind == .still && rig.stage.subject.id == "d" }, rig)
        await rig.stage.settle()
        #expect(!rig.maker.made.contains(500) && !rig.maker.made.contains(600), "made: \(rig.maker.made)")
        #expect(rig.maker.made.last == 700)
        #expect(abs(rig.stage.ink.hue - 0.7) < 0.001)
    }

    @Test func anotherFilmEndsTheReadingOfTheOneBefore() async throws {
        let rig = Rig()
        rig.stage.show(rig.film("a"))
        rig.stage.show(rig.film("b"))
        for _ in 0..<500 where !rig.pictures.ended.contains("a") { await Task.yield() }
        #expect(rig.pictures.ended.contains("a") && !rig.pictures.ended.contains("b"))
        rig.pictures.send(try Self.picture(640, 360), to: "a")
        for _ in 0..<50 { await Task.yield() }
        #expect(rig.stage.still == nil, "a late picture of the film before changes nothing")
    }

    @Test func aFilmComesBackFromTheMemory() async throws {
        let rig = Rig()
        for (id, width) in [("a", 400), ("b", 500)] { rig.pictures.memory[id] = try Self.picture(width, 200) }
        rig.stage.show(rig.film("a")); await rig.stage.settle()
        rig.stage.show(rig.film("b")); await rig.stage.settle()
        let count = rig.maker.made.count
        rig.stage.show(rig.film("a")); await rig.stage.settle()
        #expect(rig.maker.made.count == count && abs(rig.stage.ink.hue - 0.4) < 0.001)
    }

    /// The room for finished grounds is counted in bytes. Those for another size of the window go first, and the last three stay in any case.
    @Test func groundsStayWithinTheirLimit() async throws {
        let rig = Rig(), one = try #require(rig.maker.make(nil, .none, RoomGeometry(size: CGSize(width: 1180, height: 760), contentX: 216))).bytes
        rig.stage.groundLimit = one * 3
        for (id, width) in [("a", 400), ("b", 500), ("c", 600), ("d", 700)] { rig.pictures.memory[id] = try Self.picture(width, 200) }
        func show(_ id: String) async -> Int {
            let before = rig.maker.made.count
            rig.stage.show(rig.film(id)); await rig.stage.settle()
            return rig.maker.made.count - before
        }
        func resize(_ width: CGFloat) async { rig.stage.setGeometry(RoomGeometry(size: CGSize(width: width, height: 760), contentX: 216)); await rig.stage.settle() }
        func made(_ ids: String...) async -> [Int] { var all: [Int] = []; for id in ids { all.append(await show(id)) }; return all }
        await rig.stage.settle()
        #expect(await made("a", "b", "c") == [1, 1, 1])
        #expect(await made("a", "b", "c") == [0, 0, 0], "all three are there")
        await resize(1500)
        #expect(await made("b", "a") == [1, 1])
        #expect(await made("b", "a", "c") == [0, 0, 0], "the ones for the size before made room")
        rig.stage.groundLimit = 1
        #expect(await made("d") == [1])
        #expect(await made("a", "c", "d") == [0, 0, 0], "the last three stay")
        #expect(await made("b") == [1])
        await resize(1180)
        #expect(await made("c") == [1], "its ground for the first size gave way long ago")
    }

    /// What is made from a picture must not keep the picture: one of a whole window is 10 to 25 MB, and every page that was opened left one.
    @Test func whatIsMadeFromAPictureGoesWithIt() async throws {
        weak var gone: NSImage?
        do {
            let image = NSImage(cgImage: try #require(Self.bitmap(640, 360)), size: .zero)
            gone = image
            let first = try #require(RoomStagePicture(image))
            #expect(RoomStagePicture(image) == first, "the same picture each time")
            let graded = await HomeBackdrop.prepareOffMain(image)
            #expect(graded != nil && HomeBackdrop.cachedResult(for: image)?.image === graded?.image)
        }
        for _ in 0..<200 where gone != nil { await Task.yield(); autoreleasepool { _ = RunLoop.main.run(mode: .default, before: .distantPast) } }
        #expect(gone == nil)
    }

    @Test func aPointerThatMovesOnChangesNothing() async throws {
        let rig = Rig()
        rig.stage.show(rig.film("a"))
        rig.stage.show(rig.film("b"), after: 60)
        rig.stage.cancelPending()
        #expect(rig.stage.subject.id == "a")
        rig.stage.show(rig.film("c"), after: 60)
        rig.stage.show(rig.film("d"))
        #expect(rig.stage.subject.id == "d")
    }

    @Test func nothingAtAllIsAnEmptyRoom() async throws {
        let rig = Rig()
        rig.pictures.memory["a"] = try Self.picture(640, 360)
        rig.stage.show(rig.film("a")); await rig.stage.settle()
        rig.stage.show(rig.film("b"))
        await rig.stage.settle()
        #expect(rig.stage.ground?.kind == .still, "the film before stays until it is known what the next one has")
        rig.pictures.send(nil, to: "b")
        await until({ rig.stage.ground?.kind == RoomPicture.none }, rig)
        #expect(rig.stage.ground?.kind == RoomPicture.none)
    }

    @Test func anotherSizeMakesTheSameFilmAgain() async throws {
        let rig = Rig()
        rig.pictures.memory["a"] = try Self.picture(640, 360)
        rig.stage.show(rig.film("a")); await rig.stage.settle()
        var changes: [Bool] = []
        rig.stage.onGround = { changes.append($1) }
        for width in stride(from: 1181.0, through: 1300, by: 1) { rig.stage.setGeometry(RoomGeometry(size: CGSize(width: width, height: 760), contentX: 216)) }
        let before = rig.maker.made.count
        await rig.stage.settle()
        #expect(rig.stage.ground?.geometry.size.width == 1300)
        #expect(rig.maker.made.count - before <= 3, "not one for every step")
        #expect(changes.allSatisfy { !$0 }, "the same film: no change-over")
    }

    // 17
    @Test func aClearedHistoryIsNotWrittenAgainByAResize() async throws {
        let rig = Rig()
        defer { try? FileManager.default.removeItem(at: rig.folder) }
        rig.stage.keepsLastGround = { true }
        rig.pictures.memory["a"] = try Self.picture(640, 360)
        rig.stage.show(rig.film("a")); await rig.stage.settle()
        #expect(rig.stage.savesSoon)
        rig.stage.forgetLastGround()
        rig.stage.setGeometry(RoomGeometry(size: CGSize(width: 1000, height: 700), contentX: 216)); await rig.stage.settle()
        #expect(rig.stage.ground?.geometry.size.width == 1000 && !rig.stage.savesSoon)
        rig.pictures.memory["b"] = try Self.picture(500, 280)
        rig.stage.show(rig.film("b")); await rig.stage.settle()
        #expect(rig.stage.savesSoon, "another film is a new one")
    }

    // 18
    @Test func aWaitingGroundIsMadeFromItsOwnPicture() async throws {
        let rig = Rig()
        for (id, width) in [("w", 400), ("a", 500)] { rig.pictures.memory[id] = try Self.picture(width, 200) }
        rig.stage.show(rig.film("w"))
        rig.stage.show(rig.film("a"))   // waits for w's
        rig.stage.show(rig.film("c"))   // has no picture yet
        await rig.stage.settle()
        for _ in 0..<50 { await Task.yield() }
        await rig.stage.settle()
        rig.stage.show(rig.film("a")); await rig.stage.settle()
        #expect(rig.stage.ground?.kind == .still && abs((rig.stage.ground?.ink.hue ?? 0) - 0.5) < 0.001, "not the empty room under its name")
    }

    /// The order for a film that was only passed goes when the next one comes, although that one has no picture to order anything with.
    @Test func aFilmThatWasOnlyPassedIsNotMade() async throws {
        let rig = Rig()
        for (id, width) in [("w", 400), ("a", 500)] { rig.pictures.memory[id] = try Self.picture(width, 200) }
        rig.stage.show(rig.film("w")); rig.stage.show(rig.film("a")); rig.stage.show(rig.film("c"))
        await rig.stage.settle()
        for _ in 0..<50 { await Task.yield() }
        await rig.stage.settle()
        // The empty room was under way when they came; w and a were both only passed.
        #expect(rig.maker.made == [0], "\(rig.maker.made)")
    }

    // 21
    @Test func aGroundOfASizeJustPassedIsShownAndNotKept() async throws {
        let rig = Rig()
        rig.pictures.memory["a"] = try Self.picture(640, 360)
        rig.stage.show(rig.film("a")); await rig.stage.settle()
        var widths: [CGFloat] = []
        rig.stage.onGround = { ground, _ in widths.append(ground.geometry.size.width) }
        try await Task.sleep(for: RoomStage.resizeInterval)   // the interval of the ground made before
        rig.stage.setGeometry(RoomGeometry(size: CGSize(width: 1200, height: 760), contentX: 216))
        rig.stage.setGeometry(RoomGeometry(size: CGSize(width: 1210, height: 760), contentX: 216))
        await rig.stage.settle()
        #expect(widths == [1200, 1210])
    }

    /// From one size to another and back before the ground of the second is done: the one that stands there fits, the late one does not.
    @Test func aLateGroundOfAnotherSizeDoesNotReplaceTheOneThatFits() async throws {
        let rig = Rig()
        rig.pictures.memory["a"] = try Self.picture(640, 360)
        rig.stage.show(rig.film("a")); await rig.stage.settle()
        let home = try #require(rig.stage.ground).geometry
        var widths: [CGFloat] = []
        rig.stage.onGround = { ground, _ in widths.append(ground.geometry.size.width) }
        try await Task.sleep(for: RoomStage.resizeInterval)
        rig.stage.setGeometry(RoomGeometry(size: CGSize(width: 1300, height: 760), contentX: 216))
        rig.stage.setGeometry(home)
        await rig.stage.settle()
        #expect(widths.isEmpty && rig.stage.ground?.geometry == home, "\(widths)")
    }

    // MARK: The change-over

    @Test func onlyTheLatestFilmWaitsForItsTurn() {
        var mix = RoomMix<Int>()
        mix.show(1)
        #expect(mix.base == 1 && !mix.isMixing)
        mix.show(2); mix.show(3); mix.show(4)
        #expect(mix.next == 2 && mix.waiting == 4)
        let half = mix.step(0.5)
        #expect(!half && mix.base == 1)
        let whole = mix.step(0.6)
        #expect(whole)
        #expect(mix.base == 2 && mix.next == 4 && mix.waiting == nil && mix.progress == 0)
        mix.refresh(40)
        #expect(mix.next == 40 && mix.base == 2)
        _ = mix.step(1)
        #expect(mix.base == 40 && !mix.isMixing)
    }

    @Test func theViewChangesTheInkHalfWayAndRestsAfterwards() async throws {
        let rig = Rig()
        let view = RoomStageView(stage: rig.stage)
        rig.pictures.memory["a"] = try Self.picture(400, 200)
        rig.pictures.memory["b"] = try Self.picture(500, 200)
        rig.stage.show(rig.film("a")); await rig.stage.settle()
        while view.step(0.1, reducesMotion: false) {}
        #expect(abs(rig.stage.ink.hue - 0.4) < 0.001)
        rig.stage.show(rig.film("b")); await rig.stage.settle()
        _ = view.step(0.3, reducesMotion: false)
        #expect(abs(rig.stage.ink.hue - 0.4) < 0.001 && view.isAnimating)
        _ = view.step(0.2, reducesMotion: false)
        #expect(abs(rig.stage.ink.hue - 0.5) < 0.001)
        let more = view.step(0.5, reducesMotion: false)
        #expect(!more && !view.isAnimating)
        rig.stage.setFocus(.soft)
        #expect(view.isAnimating)
        _ = view.step(0.21, reducesMotion: true)
        #expect(!view.isAnimating, "a fifth of a second under Reduce Motion")
        #expect(view.hitTest(NSPoint(x: 1, y: 1)) == nil && view.isAccessibilityHidden())
    }

    /// The same film, made again when the system's switch changes; a size named by the page does not put it back.
    @Test func theSystemsSwitchesMakeTheGroundAgain() async throws {
        let rig = Rig()
        rig.pictures.memory["a"] = try Self.picture(640, 360)
        rig.stage.show(rig.film("a"))
        await until({ rig.stage.ground?.kind == .still }, rig)
        let before = rig.maker.made.count
        rig.stage.reading = .shaded
        await until({ rig.stage.ground?.geometry.reading == .shaded }, rig)
        #expect(rig.stage.ground?.geometry.reading == .shaded && rig.maker.made.count == before + 1 && rig.maker.made.last == 640)
        rig.stage.setGeometry(RoomGeometry(size: CGSize(width: 1180, height: 760), contentX: 216))
        await rig.stage.settle()
        #expect(rig.stage.ground?.geometry.reading == .shaded && rig.maker.made.count == before + 1, "nothing new to make")
        rig.stage.reading = .usual
        await until({ rig.stage.ground?.geometry.reading == .usual }, rig)
        #expect(rig.stage.ground?.geometry.reading == .usual)
    }

    // MARK: The last film on disk

    @Test func aGroundStoredForOtherSwitchesIsNotShown() async throws {
        let rig = Rig(sized: false)
        defer { try? FileManager.default.removeItem(at: rig.folder) }
        let soft = try #require(Self.bitmap(590, 380))
        func ground(_ reading: RoomReading) -> RoomGround {
            RoomGround(soft: soft, clear: soft, ink: RoomInk(hue: 0.6, saturation: 0.5, dark: true), geometry: RoomGeometry(size: CGSize(width: 1180, height: 760), contentX: 216, reading: reading), kind: .still)
        }
        rig.stage.keepsLastGround = { true }
        await rig.stage.archive.write(ground(.usual))
        let record = try String(contentsOf: rig.stage.archive.recordFile, encoding: .utf8)
        #expect(!record.contains("reading"), "the usual file is as it was")
        rig.stage.reading = .solid
        rig.stage.loadLastGround()
        #expect(rig.stage.lastGround == nil, "a picture, where the system wants none")
        await rig.stage.archive.write(ground(.solid))
        rig.stage.loadLastGround()
        #expect(rig.stage.lastGround?.geometry.reading == .solid)
    }

    @Test func theLastGroundIsReadBackAndDeletedWithTheHistory() async throws {
        let rig = Rig()
        defer { try? FileManager.default.removeItem(at: rig.folder) }
        let archive = rig.stage.archive, soft = try #require(Self.bitmap(590, 380))
        let ground = RoomGround(soft: soft, clear: soft, ink: RoomInk(hue: 0.6, saturation: 0.5, dark: true), geometry: RoomGeometry(size: CGSize(width: 1180, height: 760), contentX: 216), kind: .still)
        #expect(archive.read() == nil)
        await archive.write(ground)
        let stored = try #require(archive.read())
        #expect(stored.ink == ground.ink && stored.soft.width == 590 && stored.geometry == ground.geometry)

        rig.stage.reset()
        rig.stage.loadLastGround()
        #expect(rig.stage.lastGround == nil, "not without the history")
        rig.stage.keepsLastGround = { true }
        rig.stage.loadLastGround()
        #expect(rig.stage.lastGround != nil && rig.stage.ink == ground.ink)

        rig.stage.forgetLastGround()
        #expect(rig.stage.lastGround == nil && archive.read() == nil)
        #expect(!FileManager.default.fileExists(atPath: archive.pictureFile.path) && !FileManager.default.fileExists(atPath: archive.recordFile.path))
    }

    @Test func clearingTheHistoryAsksForTheGroundToGo() throws {
        let rig = try HomeLibraryRig(label: "room")
        defer { rig.finish() }
        var removed = 0
        let home = FlayerHomeService(library: rig.library, online: nil, isPassive: true, lastGroundRemover: { removed += 1 })
        _ = home.clearPlayHistory()
        #expect(removed == 1)
    }
}
