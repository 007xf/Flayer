import AppKit
import Combine
import SwiftUI
import Testing
@testable import Flayer

/// The wall of 最近播放: where the arrows go, what stands under a tile, and where its picture comes from.
@Suite("Recents wall", .serialized)
@MainActor struct RecentsWallTests {
    // MARK: Arrows and words

    @Test func theArrowsRunThroughTheDays() {
        let days = [["a", "b", "c", "d", "e"], ["f"], ["g", "h", "i", "j"]]
        func go(_ key: String, _ direction: HomeLayout.Direction) -> String? { RecentsWall.move(from: key, days: days, columns: 3, direction: direction) }
        #expect(go("a", .right) == "b" && go("e", .right) == "f" && go("f", .right) == "g" && go("j", .right) == nil)
        #expect(go("g", .left) == "f" && go("f", .left) == "e" && go("a", .left) == nil)
        #expect(go("a", .down) == "d" && go("b", .down) == "e")
        #expect(go("e", .down) == "f", "the next day has one film")
        #expect(go("f", .down) == "g" && go("g", .down) == "j" && go("j", .down) == nil)
        #expect(go("h", .up) == "f" && go("f", .up) == "d" && go("e", .up) == "b" && go("b", .up) == nil)
        #expect(RecentsWall.move(from: "i", days: [["a", "b", "c"], ["g", "h", "i"]], columns: 3, direction: .up) == "c")
        #expect(RecentsWall.move(from: "c", days: [["a", "b", "c"], [], ["g", "h", "i"]], columns: 3, direction: .down) == "i")
        #expect(go("x", .down) == nil)
    }

    private static func row(_ title: HomeTitle) -> RecentsRow {
        var title = title
        title.lastPlayed = HomeFixtures.epoch
        return RecentsRow.groups([title], now: HomeFixtures.epoch)[0].rows[0]
    }

    @Test func aTileSaysTheStateElseTheYearElseWhereTheFilmIs() {
        let film = Self.row(HomeFixtures.title("时轨之门 (2011).mkv", position: 1200)), series = Self.row(HomeFixtures.title("星环战记 S02E05.mkv", position: 1200))
        #expect(film.caption() == film.title.remainingText && !film.caption().isEmpty)
        #expect(series.caption() == series.state && series.caption().contains(series.title.remainingText ?? "-"))
        #expect(series.caption(compact: true) == [FlayerL10n.current == .zhHans ? "S2 · E5" : series.title.compactCaptionText, series.title.remainingText ?? ""].joined(separator: " · "))
        #expect(Self.row(HomeFixtures.title("时轨之门 (2011).mkv", watched: true)).caption(compact: true) == FL("已看完"))
        #expect(Self.row(HomeFixtures.title("时轨之门 (2011).mkv")).caption() == "2011")
        #expect(Self.row(HomeFixtures.title("未命名录像.mkv")).caption() == "Shelf") // l10n-ignore
    }

    @Test func voiceOverHearsTheStateHowMuchWasWatchedAndWhereTheFilmIs() {
        let half = Self.row(HomeFixtures.title("星环战记 S02E05.mkv", position: 1500)), done = Self.row(HomeFixtures.title("时轨之门 (2011).mkv", watched: true))
        #expect(half.spokenValue == [half.title.captionText, half.title.remainingText ?? "", FL("已看 \(FlayerL10n.percent(0.5))"), "Shelf"].joined(separator: ", "), "\(half.spokenValue)")
        #expect(done.spokenValue.contains(FL("已看完")) && done.spokenValue.hasSuffix("Shelf"), "\(done.spokenValue)")
    }

    private static func episode(_ name: String, left: Double) -> RecentsRow {
        row(HomeFixtures.title(name, position: 600, duration: 600 + left))
    }

    /// The end of a caption is the time that is left: it is never what a narrow tile cuts.
    @Test func theTimeThatIsLeftIsNeverCut() {
        func width(_ window: CGFloat, _ scale: CGFloat) -> CGFloat { RoomLayout.frame(windowSize: CGSize(width: window, height: 760)).stillWall(textScale: scale).width }
        let short = Self.episode("晴空物语 S01E03.mkv", left: 700), long = Self.episode("星环战记 S02E12.mkv", left: 4300) // l10n-ignore
        for language in [FlayerL10n.Language.zhHans, .zhHant, .en, .de, .ja, .ru] {
            FlayerL10n.$override.withValue(language) {
                let short = RecentsRow(short.title), long = RecentsRow(long.title)
                for scale in [CGFloat(1), 1.15, 1.3] {
                    for window in [CGFloat(520), 640, 700, 975, 1180] {
                        let width = width(window, scale), made = RecentsWall.captions(of: [short, long], width: width, textScale: scale)
                        let font = FlayerFit.nsFont(.roomCaption, scale: scale)
                        for row in [short, long] {
                            let text = row.caption(compact: made.isCompact)
                            #expect(text.hasSuffix(row.title.remainingText ?? "-"))
                            #expect(FlayerFit.textWidth(text, font: font) <= HomeCaptionFit.room(forTileWidth: width) * CGFloat(made.lines), "\(language) \(window) \(scale): \(text)")
                        }
                    }
                }
            }
        }
        FlayerL10n.$override.withValue(.zhHans) {
            let short = RecentsRow(short.title), long = RecentsRow(long.title)
            #expect(long.caption() == "第 2 季 · 第 12 集 · 剩余 1 小时 12 分钟" && long.caption(compact: true) == "S2 · E12 · 剩余 1 小时 12 分钟") // l10n-ignore
            for window in [CGFloat(640), 700] {
                #expect(RecentsWall.captions(of: [short, long], width: width(window, 1), textScale: 1) == .init(isCompact: true, lines: 1), "one decides for the page")
            }
            #expect(RecentsWall.captions(of: [short], width: width(700, 1), textScale: 1) == .init() && RecentsWall.captions(of: [short, long], width: width(1180, 1), textScale: 1) == .init())
            #expect(RecentsWall.captions(of: [short, long], width: width(640, 1.3), textScale: 1.3) == .init(isCompact: false, lines: 2), "the long form has two lines")
        }
        FlayerL10n.$override.withValue(.en) {
            let long = RecentsRow(long.title)
            #expect(RecentsWall.captions(of: [long], width: width(640, 1), textScale: 1).isCompact && long.caption(compact: true).hasPrefix("S2 · E12"))
        }
    }

    // MARK: Pictures

    /// Everything the pictures are asked from.
    @MainActor private final class Rig {
        let posters: FlayerPosterStore
        let folder: URL
        var stills: [String: URL] = [:], frames: [String: NSImage] = [:], records: [String: ArtworkRecord] = [:]
        var mayShow = true, generation = 0
        var asked: [[StoredStillQuery]] = []
        var framesAsked: [String] = [], opened: [String] = []
        var streams: [String: AsyncStream<PosterUpdate>.Continuation] = [:]
        var provider: Provider?
        /// How long a frame takes.
        var frameTime: Duration = .zero
        /// Asked in place of `stills`.
        var stored: (([StoredStillQuery]) async -> StoredStills)?
        /// The poster store's own streams, not those of the test.
        var isWired = false
        lazy var art = RecentsArt(posters: posters, sources: .init(
            pictures: { [unowned self] in provider },
            stored: { [unowned self] in asked.append($0); return await stored?($0) ?? StoredStills(files: stills) }, mayShowStored: { [unowned self] in mayShow },
            frame: { [unowned self] in framesAsked.append($0.key); try? await Task.sleep(for: frameTime); return frames[$0.key] }, record: { [unowned self] in records[$0] },
            updates: isWired ? nil : { [unowned self] title in
                opened.append(title.key)
                return AsyncStream { self.streams[title.key] = $0 }
            }, generation: { [unowned self] in generation }), tiles: RoomTileArt())

        init(posters: FlayerPosterStore? = nil) throws {
            folder = try ArtworkTestSupport.scratchFolder("recents-wall")
            self.posters = posters ?? FlayerPosterStore(artworkStore: nil, resolver: nil, isPassive: true)
        }
        func finish() { streams.values.forEach { $0.finish() }; try? FileManager.default.removeItem(at: folder) }

        func file(_ name: String) throws -> URL {
            let url = folder.appendingPathComponent(name + ".jpg")
            try ArtworkTestSupport.flatJPEG(width: 64, height: 36).write(to: url)
            return url
        }
        func image(_ size: CGSize = CGSize(width: 32, height: 48)) -> NSImage {
            NSImage(size: size, flipped: false) { NSColor.systemTeal.setFill(); $0.fill(); return true }
        }
        /// Runs `body` while the page asks.
        func following(_ titles: [HomeTitle], _ body: () async throws -> Void) async throws {
            let task = Task { await art.follow(titles) }
            defer { task.cancel() }
            #expect(await wait(until: { titles.allSatisfy { self.art.isAnswered($0.key) } }))
            try await body()
        }
    }

    @MainActor private final class Provider: RoomPictureProviding {
        var pictures: [String: RoomStagePicture] = [:], refused = Set<String>(), asked = 0
        func cached(_ subject: RoomSubject) -> RoomStagePicture? {
            guard case .title(let title) = subject.source else { return nil }
            return pictures[title.key]
        }
        func isRefused(_ subject: RoomSubject) -> Bool { if case .title(let title) = subject.source { return refused.contains(title.key) }; return false }
        func updates(for subject: RoomSubject) -> AsyncStream<RoomStagePicture?> { asked += 1; return AsyncStream { $0.finish() } }
    }

    private static func title(_ key: String, position: Double = 0) -> HomeTitle {
        var title = HomeFixtures.title("时轨之门.mkv", position: position)
        title.key = key
        return title
    }

    @Test func thePageAsksOnceForAllStillsAndAgainOnlyWhenAMatchOrThePermissionChanges() async throws {
        let r = try Rig(); defer { r.finish() }
        let titles = (0..<120).map { Self.title("t\($0)") }
        r.stills["t3"] = try r.file("three")
        try await r.following(titles) {
            #expect(r.asked.count == 1 && r.asked[0].count == 120)
            #expect(r.art.still(for: "t3") == .still(path: r.folder.appendingPathComponent("three.jpg").path, width: RoomTileArt.Width.tile) && r.art.still(for: "t4") == nil)
            // Longer than changes are gathered for (`RecentsArt.settling`): the page is not to ask again.
            try await Task.sleep(for: RecentsArt.settling + .milliseconds(200))
            #expect(r.asked.count == 1, "nothing has changed")
            r.stills["t4"] = try r.file("four")
            for key in ["t4", "t5", "t6"] { r.posters.invalidate(key: key) }
            #expect(await wait(until: { r.art.still(for: "t4") != nil }))
            #expect(r.asked.count == 2, "three changes at once are asked about together")
            #expect(Set(r.asked[1].map(\.key)) == ["t4", "t5", "t6"] && r.art.still(for: "t3") != nil, "and only those")
            // Taken off at once, not with the next answer.
            r.mayShow = false
            #expect(r.art.still(for: "t3") == nil)
        }
    }

    @Test func aStillInMemoryIsThereAtOnceAndAPosterOrAnotherFilmsIsNotTakenForIt() throws {
        let r = try Rig(); defer { r.finish() }
        let provider = Provider(), wide = ArtworkTestSupport.drawnImage(width: 1280, height: 720, seed: 2)
        var online = RoomStagePicture(wide); online.isOnline = true
        r.provider = provider
        provider.pictures = ["still": online, "own": RoomStagePicture(wide), "poster": RoomStagePicture(ArtworkTestSupport.drawnImage(width: 400, height: 600, seed: 3)),
                             "held": RoomStagePicture(wide, isStandIn: true), "refused": online]
        provider.refused = ["refused", "own"]
        let shown = try #require(r.art.memory(of: Self.title("still")))
        #expect(r.art.isCurrent(shown, for: Self.title("still")) && r.art.memory(of: Self.title("own")) != nil, "a picture beside the file needs no permission")
        #expect(r.art.memory(of: Self.title("held")) == nil)
        #expect(r.art.memory(of: Self.title("poster")) == nil && r.art.memory(of: Self.title("refused")) == nil && r.art.memory(of: Self.title("none")) == nil)
        provider.refused.insert("still")
        #expect(!r.art.isCurrent(shown, for: Self.title("still")), "taken off when the permission goes")
        #expect(provider.asked == 0, "no still is asked for")
    }

    /// The home page keeps its stills at the width of a card. Enlarged beside sharp neighbours it looks soft: it is the first frame only.
    @Test func aSmallStillOfTheHomePageGivesWayToTheStoredOne() async throws {
        let r = try Rig(); defer { r.finish() }
        let provider = Provider(), wide = ArtworkTestSupport.drawnImage(width: 1280, height: 720, seed: 2), cards = HomeStillImages.of(provider)
        r.provider = provider
        for (key, pixels, isOnline) in [("small", 472, true), ("sharp", 720, true), ("beside", 472, false), ("both", 472, true)] {
            _ = await cards.image(of: wide, for: key, isOnline: isOnline, pixelWidth: pixels)
        }
        provider.pictures["both"] = RoomStagePicture(wide)
        let small = try #require(r.art.memory(of: Self.title("small"))), sharp = try #require(r.art.memory(of: Self.title("sharp")))
        #expect(!small.isFinal && small.image.size.width == 472)
        #expect(sharp.isFinal && sharp.image.size.width == 720)
        #expect(try #require(r.art.memory(of: Self.title("beside"))).isFinal, "a picture beside the file comes before what a service gave")
        #expect(try #require(r.art.memory(of: Self.title("both"))).image.size.width == 1280, "the larger one that is in memory anyway")
    }

    @Test func aSlowFrameLeavesTheLetterAndOneThatCannotBeReadIsNotTriedAgain() async throws {
        let r = try Rig(); defer { r.finish() }
        r.frameTime = .milliseconds(1500)
        r.frames["slow"] = r.image(CGSize(width: 64, height: 36))
        var found: [RecentsArt.Found] = []
        let slow = Task { await r.art.search(Self.title("slow", position: 1200)) { found.append($0) } }
        #expect(await wait(until: { !found.isEmpty }))
        #expect(found == [RecentsArt.Found.none], "the letter, while the file is read")
        await slow.value
        #expect(found.count == 2 && r.opened.isEmpty)

        r.frameTime = .zero
        for _ in 0..<2 {
            let count = r.opened.count, search = Task { await r.art.search(Self.title("broken", position: 1200)) { _ in } }
            #expect(await wait(until: { r.opened.count > count }), "on to the poster")
            search.cancel()
            await search.value
        }
        #expect(r.framesAsked.filter { $0 == "broken" }.count == 1)
        try await r.following([Self.title("broken")]) {}
        let again = Task { await r.art.search(Self.title("broken", position: 1200)) { _ in } }
        #expect(await wait(until: { r.framesAsked.filter { $0 == "broken" }.count == 2 }), "the page that is opened again tries once more")
        again.cancel()
    }

    @Test func aFrameIsOnlyTakenFromADiskOfThisMac() async throws {
        let r = try Rig(); defer { r.finish() }
        let file = r.folder.appendingPathComponent("film.mkv")
        try Data([1]).write(to: file)
        let title = HomeFixtures.model([HomeFixtures.row(1, "film.mkv", daysAgo: 1, position: 1200, folder: r.folder.path)]).allTitles[0]
        try #require(title.resumeItem.url == file)
        let asked = Asked(), cache = FlayerThumbnailCache(directory: r.folder.appendingPathComponent("frames"), persistsThumbnails: { false }) { url, seconds, width in
            asked.add("\(url.lastPathComponent) \(Int(seconds)) \(width)")
            return .init(image: NSImage(size: CGSize(width: 16, height: 9)))
        }
        #expect(await RecentsArt.frame(of: title, thumbnails: cache, isLocal: { _ in false }) == nil)
        #expect(asked.all.isEmpty, "a file on a share is not opened")
        #expect(await RecentsArt.frame(of: title, thumbnails: cache, isLocal: { _ in true }) != nil)
        #expect(asked.all == ["film.mkv 1200 656"])
        #expect(RecentsArt.isOnThisMac(file) && !RecentsArt.isOnThisMac(r.folder.appendingPathComponent("gone.mkv")))
    }

    private nonisolated final class Asked: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func add(_ line: String) { lock.withLock { lines.append(line) } }
        var all: [String] { lock.withLock { lines } }
    }

    @Test func theFoundFramesHaveALimitAndGoWithTheHistory() async throws {
        let r = try Rig(); defer { r.finish() }
        func frame() -> NSImage { NSImage(cgImage: ArtworkTestSupport.drawnImage(width: 1920, height: 1080, seed: 1), size: CGSize(width: 1920, height: 1080)) }
        for index in 0..<5 {
            r.frames["f\(index)"] = frame()
            await r.art.search(Self.title("f\(index)", position: 1200)) { _ in }
        }
        // Eight megabytes each.
        #expect((0..<5).map { r.art.found(for: "f\($0)") != nil } == [false, false, true, true, true])
        r.art.removeAll()
        #expect(r.art.found(for: "f4") == nil)
        // One that was being read at that moment does not come back.
        r.frameTime = .milliseconds(400)
        r.frames["late"] = r.image()
        var given = 0
        let late = Task { await r.art.search(Self.title("late", position: 1200)) { _ in given += 1 } }
        #expect(await wait(until: { r.framesAsked.last == "late" }))
        r.art.removeAll()
        await late.value
        #expect(r.art.found(for: "late") == nil && given == 0)

        // The session drops them with the film on the ground.
        let f = try PlayerChromeFixture(), art = RecentsArt(posters: f.session.home.posters, sources: .init(frame: { _ in NSImage(size: CGSize(width: 16, height: 9)) }))
        f.session.slots.set(art, for: FlayerSession.recentsArtSlot)
        await art.search(Self.title("film", position: 1200)) { _ in }
        #expect(f.session.recentsArt === art && art.found(for: "film") != nil)
        f.session.forgetPictures()
        #expect(art.found(for: "film") == nil)
    }

    @Test func aFrameComesBeforeThePosterAndOnlyForAFilmThatWasLeftInTheMiddle() async throws {
        let r = try Rig(); defer { r.finish() }
        r.frames = ["left": r.image(CGSize(width: 64, height: 36)), "new": r.image()]
        var found: RecentsArt.Found?
        await r.art.search(Self.title("left", position: 1200)) { found = $0 }
        guard case .frame? = found else { Issue.record("\(String(describing: found))"); return }
        #expect(r.opened.isEmpty && r.framesAsked == ["left"])
        await r.art.search(Self.title("left", position: 1200)) { found = $0 }
        #expect(r.framesAsked == ["left"], "it is kept")
        #expect(r.art.found(for: "left") != nil)
        r.generation += 1
        #expect(r.art.found(for: "left") == nil, "not after the history was cleared")

        let search = Task { await r.art.search(Self.title("new")) { found = $0 } }
        #expect(await wait(until: { r.opened == ["new"] }))
        #expect(r.framesAsked == ["left"], "a film that was not begun has no place to take a frame from")
        search.cancel()
    }

    /// Played further, a film gets another frame; the old one stands until then.
    @Test func aFilmPlayedFurtherKeepsItsPictureUntilTheNextIsThere() async throws {
        let r = try Rig(); defer { r.finish() }
        r.frames["left"] = r.image(CGSize(width: 64, height: 36))
        var found: [RecentsArt.Found] = []
        await r.art.search(Self.title("left", position: 1200)) { found.append($0) }
        r.frames["left"] = r.image(CGSize(width: 64, height: 36))
        await r.art.search(Self.title("left", position: 1500)) { found.append($0) }
        #expect(found.count == 2 && found[0] != found[1] && r.framesAsked.count == 2)
        #expect(found.allSatisfy { if case .frame = $0 { true } else { false } }, "nothing came between: \(found)")
        // The questions for the stills are the same, so that nothing is asked again.
        #expect(RecentsArt.question(Self.title("left", position: 1200)) == RecentsArt.question(Self.title("left", position: 1500)))
    }

    @Test func aLaterPosterReplacesTheLetter() async throws {
        let r = try Rig(); defer { r.finish() }
        var found: RecentsArt.Found?
        let search = Task { await r.art.search(Self.title("film")) { found = $0 } }
        defer { search.cancel() }
        #expect(await wait(until: { found == RecentsArt.Found.none }), "no poster yet: the letter")
        r.streams["film"]?.yield(PosterUpdate(image: r.image(), source: .generated, revision: 0))
        #expect(await wait(until: { if case .composed? = found { true } else { false } }))
        #expect(r.opened == ["film"])
    }

    @Test func thePosterStoreSaysWhichFilmGotAPosterAndADrawnNameIsNoPicture() async throws {
        let rig = try HomeLibraryRig(label: "recents-wall-published"); defer { rig.finish() }
        let store = try #require(rig.library.artworkStore), title = Self.title("film")
        try store.store(ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 300, height: 450, seed: 3)), key: "film", source: .sidecar)
        let posters = FlayerPosterStore(artworkStore: store, resolver: nil, isPassive: false)
        var published: [String] = []
        let watch = posters.posterPublished.sink { published.append($0) }
        defer { watch.cancel() }
        let reading = Task { for await _ in posters.updates(for: title, pixelWidth: 100) {} }
        defer { reading.cancel() }
        #expect(await wait(until: { published == ["film"] }))
        let file = try #require(posters.publishedFile(for: title), "the file is known when it is said")

        // Flayer drew it: with a frame of the film in it, it is a picture of the film; with the name alone it is not.
        for (stamp, wanted) in [("x|f", RecentsArt.Found.poster(.poster(path: file.path, width: RoomTileArt.Width.tile))), ("x|t", .none)] {
            let record = ArtworkRecord(titleKey: "film", source: .generated, provider: "", providerID: "", fileName: "a.jpg", fileSize: 1, width: 2, height: 3, sourceStamp: stamp,
                                       fetchedAt: .distantPast, expiresAt: nil, attempts: 0, userLocked: false, lastUsedAt: .distantPast)
            let drawn = PosterUpdate(image: NSImage(size: CGSize(width: 2, height: 3)), source: .generated, revision: 1)
            var found: RecentsArt.Found?
            await RecentsArt(posters: posters, sources: .init(record: { _ in record }, updates: { _ in AsyncStream { $0.yield(drawn); $0.finish() } }), tiles: RoomTileArt())
                .search(title) { found = $0 }
            #expect(found == wanted, "\(stamp)")
        }
    }

    // MARK: In a window

    private struct Page: View {
        let titles: [HomeTitle]
        let home: FlayerHomeService
        let art: RecentsArt
        var body: some View {
            RoomPage(page: "recents", focus: .soft) { _ in
                RecentsPage(titles: titles, home: home, art: art, clock: { HomeFixtures.epoch }, choose: { _ in }, perform: { _, _ in })
            }
        }
    }

    /// The page in a window of 1180.
    private func withWindow(_ r: Rig, _ titles: [HomeTitle], _ run: (RoomPageStage) async throws -> Void) async throws {
        let rig = try HomeLibraryRig(label: "recents-wall-home"); defer { rig.finish() }
        let home = FlayerHomeService(library: rig.library, preferences: FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("prefs.json")), online: nil,
                                     builder: HomeFixtures.builder, isPassive: true)
        let size = CGSize(width: 1180, height: 760), frame = RoomLayout.frame(windowSize: size)
        let stage = await RoomPageStage(Page(titles: titles, home: home, art: r.art).environment(\.roomFrame, frame), size: CGSize(width: frame.contentWidth, height: size.height))
        defer { stage.close() }
        try await run(stage)
    }

    private static func history(_ count: Int) -> [HomeTitle] {
        (0..<count).map { index in var title = title("t\(index)"); title.lastPlayed = HomeFixtures.epoch.addingTimeInterval(-Double(index) * 60); return title }
    }

    @Test func onlyATileInSightWithoutAStillOpensThePosterOfItsFilm() async throws {
        let r = try Rig(); defer { r.finish() }
        let provider = Provider(), titles = Self.history(400)
        r.provider = provider
        for index in stride(from: 0, to: 400, by: 2) { r.stills["t\(index)"] = try r.file("even") }
        // The library names a still whose file is gone.
        r.stills["t2"] = r.folder.appendingPathComponent("gone.jpg")
        try await withWindow(r, titles) { stage in
            #expect(await stage.until { r.opened.contains("t1") && r.opened.contains("t2") }, "without its still a film goes on to its poster: \(r.opened)")
            // No other poster is to be opened: these films ask for one without a delay.
            try? await Task.sleep(for: .milliseconds(450))
            await stage.settle()
            #expect(r.opened.allSatisfy { $0 == "t2" || Int($0.dropFirst())! % 2 == 1 }, "a film with a still needs no poster: \(r.opened)")
            #expect(r.opened.count <= 13 && Set(r.opened).count == r.opened.count, "\(r.opened)")
            #expect(r.framesAsked.isEmpty && r.asked.count == 1)
            // The file is one flat grey; a letter has a coloured ground.
            let tile = try #require(stage.frames["home.recents.row.t0"]), picture = try stage.picture(), scale = CGFloat(picture.pixelsWide) / stage.host.bounds.width
            let colour = try #require(picture.colorAt(x: Int((tile.minX + 40) * scale), y: Int((tile.minY + 40) * scale))?.usingColorSpace(.sRGB))
            #expect(abs(colour.redComponent - 0.5) < 0.12 && abs(colour.redComponent - colour.blueComponent) < 0.02 && abs(colour.redComponent - colour.greenComponent) < 0.02, "\(colour)")
            try await stage.scroll(to: 6000)
            #expect(await stage.until { r.opened.contains { Int($0.dropFirst())! > 60 } })
            #expect(r.asked.count == 1, "nothing is asked of the library while the page is scrolled")
            #expect(provider.asked == 0, "and no still is fetched")
        }
    }

    /// The poster store reads the row of every film that comes into sight. That is no news to the page, which has read it already.
    @Test func thePostersThatComeIntoSightDoNotMakeThePageAskAgain() async throws {
        let library = try HomeLibraryRig(label: "recents-wall-store"); defer { library.finish() }
        let store = try #require(library.library.artworkStore), titles = Self.history(90)
        let poster = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 100, height: 150, seed: 3))
        for title in titles { _ = try store.store(poster, key: title.key, source: .online, provider: "tmdb", providerID: "7") }
        let r = try Rig(posters: FlayerPosterStore(artworkStore: store, resolver: nil, isPassive: false)); defer { r.finish() }
        r.isWired = true
        r.stored = { questions in
            let records = store.records(forKeys: questions.map(\.key))
            return StoredStills(decisions: records.compactMapValues { StoredMatchDecision($0) })
        }
        try await withWindow(r, titles) { stage in
            @MainActor func learned() -> Int { titles.filter { r.posters.lookupFacts(forKey: $0.key) != nil }.count }
            #expect(await stage.until { learned() >= 6 })
            for offset in [CGFloat(1500), 3000, 4500] {
                let before = learned()
                try await stage.scroll(to: offset)
                #expect(await stage.until { learned() > before })
                // What the store has read is not to make the page ask: longer than changes are gathered for.
                try await Task.sleep(for: RecentsArt.settling + .milliseconds(200))
            }
            #expect(r.asked.count == 1, "\(r.asked.map(\.count))")
            // One that is matched anew is asked about, alone.
            r.posters.invalidate(key: "t0")
            #expect(await stage.until { r.asked.count == 2 })
            #expect(r.asked.last?.map(\.key) == ["t0"])
        }
    }
}
