import AppKit
import Observation
import Testing
@testable import Flayer

/// A stills service in the test's hand: what is in memory, streams it feeds, and what it was asked for.
@MainActor
private final class FakeStills: RoomStillSource {
    var memory: [TitleStillSubject: TitleStill] = [:]
    private var streams: [TitleStillSubject: AsyncStream<TitleStill?>.Continuation] = [:]
    private(set) var lookups = 0
    private(set) var asked: [TitleStillSubject] = []
    private(set) var ended: [TitleStillSubject] = []
    @Observable @MainActor final class News { var count = 0 }
    /// Raised by hand: the subject may have a still now.
    let news = News()

    func revision(of subject: TitleStillSubject) -> Int { news.count }
    func cached(_ subject: TitleStillSubject) -> TitleStill? { lookups += 1; return memory[subject] }
    func updates(for subject: TitleStillSubject) -> AsyncStream<TitleStill?> {
        asked.append(subject)
        return AsyncStream { continuation in
            streams[subject] = continuation
            continuation.onTermination = { [weak self] _ in Task { @MainActor in self?.ended.append(subject) } }
        }
    }
    func send(_ still: TitleStill?, to subject: TitleStillSubject) { streams[subject]?.yield(still) }
    func finish(_ subject: TitleStillSubject) { streams[subject]?.finish() }
}

/// What a stream gave: the width of each picture, 0 for "there is none".
@MainActor
private final class Reader {
    private(set) var widths: [Int] = []
    private(set) var isOver = false
    private var task: Task<Void, Never>?

    init(_ stream: AsyncStream<RoomStagePicture?>) {
        task = Task { @MainActor [weak self] in
            for await picture in stream { self?.widths.append(picture?.image.width ?? 0) }
            self?.isOver = true
        }
    }
    func stop() { task?.cancel() }
}

@Suite("The stills on the ground", .serialized)
@MainActor struct RoomPictureStillsTests {
    private static func image(_ width: Int, _ height: Int) throws -> NSImage {
        NSImage(cgImage: try #require(RoomStageTests.bitmap(width, height)), size: NSSize(width: width, height: height))
    }
    private static func still(_ width: Int, _ source: TitleStill.Source = .sidecar) throws -> TitleStill {
        TitleStill(image: try image(width, width * 9 / 16), file: nil, pixelWidth: width, pixelHeight: width * 9 / 16, source: source)
    }

    @MainActor private struct Rig {
        let library: HomeLibraryRig, session: FlayerSession, stills = FakeStills(), title: HomeTitle, provider: RoomPictureProvider
        var home: RoomSubject { RoomSubject(id: title.key, source: .title(title)) }
        var stage: RoomStage { session.ui.stage }

        /// `patience` nil: longer than any test, so that only an answer can empty the room. No history: no poster is made for the film.
        init(poster: NSImage? = nil, patience: Duration? = nil, isPassive: Bool = false) async throws {
            library = try HomeLibraryRig(label: "room-stills")
            try library.insert("Harbor Lights (2021).mkv", daysAgo: 1, position: 900)
            let prefs = FlayerPreferencesStore(fileURL: library.root.appendingPathComponent("prefs.json"))
            let defaults = FlayerInMemoryDefaults()
            let playlist = PlaylistStore(fileURL: library.root.appendingPathComponent("playlist.json"), defaults: defaults, persistHistory: false)
            session = FlayerSession(controller: PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                                                    playlist: playlist, library: library.library, commandDefaults: defaults))
            session.home = FlayerHomeService(library: library.library, preferences: prefs, online: nil, builder: HomeFixtures.builder, isPassive: isPassive)
            session.attachedPreferences = prefs
            await session.home.model.refreshAndWait()
            session.home.posters.recordsHistory = false
            title = try #require(session.home.model.model.allTitles.first)
            if let poster { session.home.posters.seed(poster, forKey: title.key) }
            provider = RoomPictureProvider(session: session, stills: stills, patience: patience ?? .seconds(600))
            session.ui.stage.provider = provider
            session.ui.stage.setGeometry(RoomGeometry(size: CGSize(width: 118, height: 76), contentX: 21, scale: 1))
        }
        func finish() async { stage.reset(); await session.controller.shutdown(); library.finish() }
    }

    private func with(poster: NSImage? = nil, patience: Duration? = nil, isPassive: Bool = false, _ run: (Rig) async throws -> Void) async throws {
        let rig = try await Rig(poster: poster, patience: patience, isPassive: isPassive)
        do { try await run(rig) } catch { await rig.finish(); throw error }
        await rig.finish()
    }

    /// Long enough for anything that is on its way to arrive.
    private func rest() async { try? await Task.sleep(for: .milliseconds(120)) }

    private static var query: DriveLookupQuery {
        get throws { try #require(DriveLookupQuery(parsed: MediaTitleParser.parse(url: URL(fileURLWithPath: "/fixture/Harbor Lights (2021).mkv")), kind: .film)) }
    }
    private static func chart(_ path: String? = "/a.jpg", score: Double? = nil) -> VodChartEntry {
        var entry = VodChartEntry(id: 7, title: "Harbor Lights", originalTitle: "", year: 2021, weekday: nil)
        entry.backdropPath = path; entry.score = score
        return entry
    }
    private static func item(position: Int = 0, tag: String = "t1") throws -> MediaServerItem {
        try JSONDecoder().decode(MediaServerItem.self, from: Data(#"{"Id":"s1","Name":"Harbor Lights","Type":"Movie","BackdropImageTags":["\#(tag)"],"UserData":{"PlaybackPositionTicks":\#(position)}}"#.utf8))
    }

    // MARK: The order of the pictures

    @Test func aStillInMemoryIsInTheFirstFrame() async throws {
        try await with(poster: Self.image(200, 300)) { rig in
            rig.stills.memory[.home(rig.title)] = try Self.still(640)
            rig.stage.show(rig.home)
            #expect(rig.stage.still?.width == 640, "before anything was waited for")
            #expect(rig.provider.cached(rig.home)?.isStandIn == false)
            let reader = Reader(rig.provider.updates(for: rig.home)); defer { reader.stop() }
            #expect(await wait(until: { !reader.widths.isEmpty }))
            await rest()
            #expect(reader.widths == [640], "the poster is not wanted any more: \(reader.widths)")
        }
    }

    @Test func thePosterStandsThereUntilTheStillComesAndALaterStillReplacesAnEarlierOne() async throws {
        try await with(poster: Self.image(200, 300)) { rig in
            rig.stage.show(rig.home)
            #expect(await wait(until: { rig.stage.ground?.kind == .poster && rig.stills.asked == [.home(rig.title)] }))
            #expect(rig.stage.still == nil)
            for width in [640, 960] {
                rig.stills.send(try Self.still(width), to: .home(rig.title))
                #expect(await wait(until: { rig.stage.still?.width == width }), "\(width)")
            }
            await rig.stage.settle()
            #expect(rig.stage.ground?.kind == .still)
        }
    }

    /// The poster (here a wide one, a frame of the file) comes after the still: the still stays.
    @Test func aPosterThatComesLateDoesNotTakeThePlaceOfTheStill() async throws {
        try await with { rig in
            rig.stills.memory[.home(rig.title)] = try Self.still(640)
            rig.stage.show(rig.home)
            #expect(await wait(until: { rig.stills.asked.count == 1 }))
            let reader = Reader(rig.provider.updates(for: rig.home)); defer { reader.stop() }
            rig.session.home.posters.seed(try Self.image(320, 180), forKey: rig.title.key)
            let late = Reader(rig.provider.updates(for: rig.home)); defer { late.stop() }
            #expect(await wait(until: { late.widths == [640] }))
            await rest()
            #expect(late.widths == [640] && reader.widths == [640], "\(late.widths) \(reader.widths)")
            // What a page holds is told to the room directly.
            rig.stage.show(RoomSubject(id: rig.title.key, source: .pictures(still: try Self.image(320, 180), poster: nil)))
            await rest()
            #expect(rig.stage.still?.width == 640)
        }
    }

    /// The page has a wide picture of the film; the service knows a frame of the file first, and the film's still later or never. The frame
    /// is better than a poster and than the page's own small frame, and nothing else.
    @Test(arguments: [false, true]) func aFrameDoesNotTakeThePlaceOfThePagesWidePicture(inMemory: Bool) async throws {
        try await with { rig in
            let query = try Self.query, own = TitleStillSubject.drive(query), wide = try Self.image(780, 440), poster = try Self.image(200, 300)
            @MainActor func show(_ still: NSImage?, holdsFrame: Bool = false) {
                rig.stage.show(RoomSubject(id: "a", source: .drive(query, still: still, poster: poster), holdsFrame: holdsFrame))
            }
            if inMemory { rig.stills.memory[own] = try Self.still(1280, .frame) }
            show(wide)
            #expect(rig.stage.still?.width == 780, "from the first frame on")
            #expect(await wait(until: { rig.stills.asked.count == 1 }))
            rig.stills.send(try Self.still(1280, .frame), to: own)
            await rest()
            #expect(rig.stage.still?.width == 780, "the frame stays away")
            let final = try Self.still(960)
            rig.stills.memory[own] = final
            rig.stills.send(final, to: own)
            #expect(await wait(until: { rig.stage.still?.width == 960 }), "the film's own still takes the place of both")
            show(try Self.image(790, 440))
            await rest()
            #expect(rig.stage.still?.width == 960)
        }
    }

    @Test func aFrameStandsInForAPosterAndForTheSmallFrameOfThePageUntilTheWidePictureComes() async throws {
        try await with { rig in
            let query = try Self.query, own = TitleStillSubject.drive(query), poster = try Self.image(200, 300)
            for (index, small) in [nil, try Self.image(480, 270)].enumerated() {
                @MainActor func show(_ still: NSImage?, holdsFrame: Bool) {
                    rig.stage.show(RoomSubject(id: "\(index)", source: .drive(query, still: still, poster: poster), holdsFrame: holdsFrame))
                }
                show(small, holdsFrame: small != nil)
                let asked = rig.stills.asked.count
                #expect(await wait(until: { rig.stills.asked.count > asked || (index == 0 && !rig.stills.asked.isEmpty) }))
                rig.stills.send(try Self.still(1280, .frame), to: own)
                #expect(await wait(until: { rig.stage.still?.width == 1280 }), "\(index): the frame is there")
                show(try Self.image(780, 440), holdsFrame: false)
                #expect(await wait(until: { rig.stage.still?.width == 780 }), "\(index): the page's wide picture takes its place")
            }
        }
    }

    /// Flayer makes the picture of a film without a poster from the video: wide, and still only a frame.
    @Test func aWidePictureInThePlaceOfAPosterIsAFrame() async throws {
        try await with(poster: Self.image(320, 180)) { rig in
            rig.stage.show(rig.home)
            #expect(await wait(until: { rig.stage.still?.width == 320 && rig.stills.asked.count == 1 }))
            rig.stills.send(try Self.still(1280, .frame), to: .home(rig.title))
            #expect(await wait(until: { rig.stage.still?.width == 1280 }))
        }
    }

    // MARK: Without a still

    @Test func aFilmThatCertainlyHasNoStillKeepsItsPoster() async throws {
        try await with(poster: Self.image(200, 300)) { rig in
            let reader = Reader(rig.provider.updates(for: rig.home)); defer { reader.stop() }
            #expect(await wait(until: { reader.widths == [200] && rig.stills.asked.count == 1 }))
            rig.stills.send(nil, to: .home(rig.title))
            await rest()
            #expect(reader.widths.allSatisfy { $0 == 200 }, "\(reader.widths)")
        }
    }

    // MARK: A still that is taken back

    /// The film's match was corrected: its stream gives the old still once more, then another one, or says that there is none.
    @Test func aStillOfAFormerMatchGivesWayToTheNewOneOrToThePoster() async throws {
        for poster in [true, false] {
            try await with(poster: poster ? Self.image(200, 300) : nil) { rig in
                let own = TitleStillSubject.home(rig.title)
                rig.stills.memory[own] = try Self.still(640)
                rig.stage.show(rig.home)
                #expect(await wait(until: { rig.stage.ground?.kind == .still && rig.stills.asked.count == 1 }))
                rig.stills.send(try Self.still(640), to: own)
                rig.stills.send(try Self.still(960), to: own)
                #expect(await wait(until: { rig.stage.still?.width == 960 }))
                rig.stills.memory[own] = nil
                rig.stills.send(nil, to: own)
                #expect(await wait(5, until: { rig.stage.ground?.kind == (poster ? .poster : RoomPicture.none) }), "\(poster)")
                #expect(rig.stage.still == nil && rig.stage.knownPicture(for: rig.title.key)?.kind != .still)
                #expect(rig.session.roomCue(for: rig.title.resumeItem.url).still == nil, "nor does it go into the film")
                rig.stills.send(try Self.still(1280), to: own)
                #expect(await wait(5, until: { rig.stage.still?.width == 1280 }), "one that is found later is taken")
            }
        }
    }

    /// The room kept the still of a film that was here before; the service has forgotten it since.
    @Test func aStillThatTheServiceForgotGoesWhenTheFilmComesBack() async throws {
        try await with(poster: Self.image(200, 300)) { rig in
            let own = TitleStillSubject.home(rig.title), other = RoomSubject(id: "other", source: .pictures(still: try Self.image(320, 180), poster: nil))
            rig.stills.memory[own] = try Self.still(640)
            rig.stage.show(rig.home); await rig.stage.settle()
            rig.stage.show(other); await rig.stage.settle()
            rig.stills.memory[own] = nil
            rig.stage.show(rig.home)
            #expect(await wait(until: { rig.stills.asked.count == 2 }))
            await rest()
            #expect(rig.stage.still?.width == 640, "it may only have made room for others in the memory")
            rig.stills.send(nil, to: own)
            #expect(await wait(5, until: { rig.stage.ground?.kind == .poster && rig.stage.still == nil }))
            // Known by now: the next time the wrong one is not even in the first frame.
            rig.stage.show(other); await rig.stage.settle()
            rig.stage.show(rig.home)
            #expect(rig.stage.still == nil)
        }
    }

    /// The service has room for a few large pictures only: one that made room for others is the film's all the same. Only a picture of another
    /// match is not.
    @Test func aStillThatOnlyMadeRoomInTheMemoryStaysAndOneOfAnotherMatchGoes() async throws {
        try await with(poster: Self.image(200, 300)) { rig in
            let own = TitleStillSubject.home(rig.title), url = rig.title.resumeItem.url
            rig.stills.memory[own] = try Self.still(640)
            rig.stage.show(rig.home)
            let card = Reader(rig.provider.stills(for: rig.home)); defer { card.stop() }
            #expect(await wait(until: { rig.stage.ground?.kind == .still && rig.stills.asked.count == 2 }))
            rig.stills.memory = [:]
            rig.stills.finish(own)
            await rest()
            #expect(rig.stage.still?.width == 640 && card.widths.isEmpty && !rig.provider.isWithoutStill(rig.home))
            #expect(rig.session.roomCue(for: url).still?.width == 640)
            #expect(rig.stills.asked.count <= 2, "and nobody asks again without a reason")
            rig.session.home.posters.invalidate(key: rig.title.key)
            #expect(rig.session.roomCue(for: url).still == nil, "from this moment on")
            #expect(await wait(5, until: { rig.stage.ground?.kind == .poster && card.widths == [0] }), "\(card.widths)")
            #expect(await wait(until: { rig.stills.asked.count == 4 }))
            rig.stills.send(try Self.still(960), to: own)
            rig.stage.show(RoomSubject(id: "other", source: .pictures(still: try Self.image(320, 180), poster: nil)))
            #expect(rig.session.roomCue(for: url).still == nil)
        }
    }

    /// The room keeps the still of a film shown before, also when the service has let go of it and says nothing within the time limit.
    @Test func aKeptStillGoesWithItsMatchEvenAfterTheTimeLimit() async throws {
        try await with(patience: .milliseconds(80)) { rig in
            let own = TitleStillSubject.home(rig.title)
            rig.stills.memory[own] = try Self.still(640)
            rig.stage.show(rig.home); await rig.stage.settle()
            rig.stage.show(RoomSubject(id: "other", source: .pictures(still: try Self.image(320, 180), poster: nil))); await rig.stage.settle()
            rig.stills.memory = [:]
            rig.stage.show(rig.home)
            try? await Task.sleep(for: .milliseconds(300))
            #expect(rig.stage.still?.width == 640)
            rig.session.home.posters.invalidate(key: rig.title.key)
            #expect(await wait(5, until: { rig.stage.ground?.kind == RoomPicture.none && rig.stage.still == nil }))
        }
    }

    /// The room keeps the still of a film shown before, and nobody listens to the service for that film meanwhile. One from an online service is
    /// not shown again after the permission went, not even in the first frame; one that lies beside the file needs none.
    @Test(arguments: [TitleStill.Source.tmdb, .sidecar]) func aKeptStillFromAnOnlineServiceStaysAwayWithoutThePermission(_ source: TitleStill.Source) async throws {
        try await with { rig in
            let query = try Self.query, own = TitleStillSubject.drive(query), frame = try Self.image(480, 270), prefs = try #require(rig.session.attachedPreferences)
            let other = RoomSubject(id: "other", source: .pictures(still: try Self.image(320, 180), poster: nil))
            @MainActor func film(withoutOnline: Bool = false) -> RoomSubject {
                RoomSubject(id: "film", source: .drive(query, still: frame, poster: nil), holdsFrame: true, withoutOnline: withoutOnline)
            }
            prefs.value.persistHistory = true
            prefs.keepOnlinePosterMatching()
            rig.stage.show(film())
            #expect(await wait(until: { rig.stills.asked == [own] }))
            rig.stills.send(try Self.still(1280, source), to: own)
            #expect(await wait(until: { rig.stage.still?.width == 1280 }))
            await rig.stage.settle()
            rig.stage.show(other); await rig.stage.settle()
            rig.stage.show(film())
            #expect(rig.stage.still?.width == 1280, "with the permission it is there at once")
            rig.stage.show(other); await rig.stage.settle()
            prefs.turnOffOnlinePosterMatching()
            let left = source == .sidecar ? 1280 : 480
            rig.stage.show(film(withoutOnline: true))
            #expect(rig.stage.still?.width == left, "from the first frame on")
            await rig.stage.settle()
            #expect(rig.stage.knownPicture(for: "film")?.image.width == left)
            // The service knows nothing without the permission, and does not say so.
            rig.stills.finish(own)
            await rest(); await rig.stage.settle()
            #expect(rig.stage.still?.width == left && rig.stage.knownPicture(for: "film")?.image.width == left, "and it stays so")
        }
    }

    /// The permission goes while the still stands there, and somebody else has been given a frame of the file before the room looks. The service has
    /// nothing more to say to the room by itself.
    @Test func theStillThatStandsThereGoesWithThePermissionAlsoWhenTheServiceHasAFrameByThen() async throws {
        try await with { rig in
            let query = try Self.query, own = TitleStillSubject.drive(query), prefs = try #require(rig.session.attachedPreferences)
            prefs.value.persistHistory = true
            prefs.keepOnlinePosterMatching()
            rig.stage.show(RoomSubject(id: "film", source: .drive(query, still: nil, poster: nil)))
            #expect(await wait(until: { rig.stills.asked == [own] }))
            rig.stills.send(try Self.still(1280, .tmdb), to: own)
            #expect(await wait(until: { rig.stage.still?.width == 1280 }))
            rig.stills.finish(own)
            await rest(); await rig.stage.settle()
            rig.stills.memory[own] = try Self.still(640, .frame)
            prefs.turnOffOnlinePosterMatching()
            #expect(rig.stage.still?.width != 1280, "not even the film that is started now")
            #expect(await wait(until: { rig.stills.asked.count == 2 }), "it is asked again")
            #expect(rig.stage.knownPicture(for: "film")?.image.width != 1280)
            rig.stills.send(try Self.still(640, .frame), to: own)
            #expect(await wait(until: { rig.stage.still?.width == 640 }))
        }
    }

    /// A frame of the file only stands in for the still: what makes a better one possible is a reason to ask again, once.
    @Test func aFrameIsKeptAndTheServiceIsAskedAgainOnceForEachChange() async throws {
        for source in [TitleStill.Source.frame, .sidecar] {
            try await with { rig in
                let query = try Self.query, own = TitleStillSubject.drive(query), grounds = Grounds(), prefs = try #require(rig.session.attachedPreferences)
                prefs.value.persistHistory = true
                prefs.turnOffOnlinePosterMatching()
                rig.stage.onGround = { ground, changes in if changes { grounds.kinds.append(ground.kind) } }
                rig.stage.show(RoomSubject(id: "film", source: .drive(query, still: nil, poster: nil)))
                #expect(await wait(until: { rig.stills.asked == [own] }))
                rig.stills.send(TitleStill(image: try Self.image(640, 360), file: nil, pixelWidth: 640, pixelHeight: 360, source: source), to: own)
                rig.stills.finish(own)
                #expect(await wait(until: { rig.stage.ground?.kind == .still }))
                await rest()
                #expect(rig.stills.asked.count == 1, "without a change nobody asks")
                prefs.keepOnlinePosterMatching()
                if source == .frame { #expect(await wait(until: { rig.stills.asked.count == 2 })) }
                rig.stills.finish(own)
                await rest()
                #expect(rig.stills.asked.count == (source == .frame ? 2 : 1), "\(source)")
                await rig.stage.settle()
                #expect(rig.stage.still?.width == 640 && grounds.kinds.last == .still && grounds.kinds.filter { $0 == .still }.count == 1, "\(source) \(grounds.kinds)")
            }
        }
    }

    // MARK: The service says that there may be a still now

    /// The provider under the stage, which writes down the pictures it gives.
    @MainActor private final class Log: RoomPictureProviding {
        let provider: RoomPictureProvider
        private(set) var widths: [Int] = []
        init(_ provider: RoomPictureProvider) { self.provider = provider }
        func cached(_ subject: RoomSubject) -> RoomStagePicture? { provider.cached(subject) }
        func stills(for subject: RoomSubject) -> AsyncStream<RoomStagePicture?> { provider.stills(for: subject) }
        func isWithoutStill(_ subject: RoomSubject) -> Bool { provider.isWithoutStill(subject) }
        func stillVersion(of subject: RoomSubject) -> UInt64? { provider.stillVersion(of: subject) }
        func updates(for subject: RoomSubject) -> AsyncStream<RoomStagePicture?> {
            let updates = provider.updates(for: subject)
            return AsyncStream { continuation in
                let task = Task { @MainActor in
                    for await picture in updates { widths.append(picture?.image.width ?? 0); continuation.yield(picture) }
                    continuation.finish()
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        }
    }

    private static func frame(_ width: Int) throws -> TitleStill {
        TitleStill(image: try image(width, width * 9 / 16), file: nil, pixelWidth: width, pixelHeight: width * 9 / 16, source: .frame)
    }

    /// A film of a drive stands on the ground after the first answer of the service; `log` has what the stage was given.
    private func withDriveFilm(_ first: TitleStill?, _ run: (Rig, TitleStillSubject, Log, Grounds) async throws -> Void) async throws {
        try await with { rig in
            let query = try Self.query, own = TitleStillSubject.drive(query), log = Log(rig.provider), grounds = Grounds()
            let prefs = try #require(rig.session.attachedPreferences)
            prefs.value.persistHistory = true
            prefs.keepOnlinePosterMatching()
            rig.stage.provider = log
            rig.stage.onGround = { ground, changes in if changes { grounds.kinds.append(ground.kind) } }
            rig.stage.show(RoomSubject(id: "film", source: .drive(query, still: nil, poster: try Self.image(200, 300))))
            #expect(await wait(until: { rig.stills.asked == [own] && log.widths == [200] }))
            if let first {
                rig.stills.send(first, to: own)
                #expect(await wait(until: { rig.stage.ground?.kind == .still }))
            }
            rig.stills.finish(own)
            await rest()
            #expect(rig.stills.asked.count == 1)
            try await run(rig, own, log, grounds)
        }
    }

    /// Raises the number and waits until the service was asked again, once.
    private func tell(_ rig: Rig) async {
        let before = rig.stills.asked.count
        rig.stills.news.count += 1
        #expect(await wait(5, until: { rig.stills.asked.count == before + 1 }))
        await rest()
        #expect(rig.stills.asked.count == before + 1)
    }

    @Test func newsOfAStillAsksOnceMoreWhileThereIsNoneOrOnlyAFrame() async throws {
        for first in [nil, try Self.frame(480)] {
            try await withDriveFilm(first) { rig, own, log, _ in
                let before = log.widths
                await tell(rig)
                #expect(log.widths == before && rig.stage.still?.width == first?.pixelWidth, "it stays meanwhile")
                rig.stills.send(try Self.still(960), to: own)
                rig.stills.finish(own)
                #expect(await wait(5, until: { rig.stage.still?.width == 960 }))
                await rest()
                #expect(log.widths == before + [960] && rig.stills.asked.count == 2)
            }
        }
    }

    @Test func newsOfAStillReplacesTheOneThatStandsThereOnlyByTheAnswer() async throws {
        try await withDriveFilm(try Self.still(640)) { rig, own, log, grounds in
            await tell(rig)
            #expect(rig.stage.still?.width == 640 && log.widths == [200, 640])
            rig.stills.send(try Self.still(960), to: own)
            rig.stills.finish(own)
            #expect(await wait(5, until: { rig.stage.still?.width == 960 }))
            await rest(); await rig.stage.settle()
            #expect(log.widths == [200, 640, 960] && grounds.kinds.suffix(2) == [.still, .still] && rig.stills.asked.count == 2)
        }
    }

    @Test func theSameStillAgainDoesNotMakeTheGroundAgain() async throws {
        let still = try Self.still(640)
        try await withDriveFilm(still) { rig, own, log, grounds in
            await rig.stage.settle()
            let ground = try #require(rig.stage.ground), kinds = grounds.kinds
            await tell(rig)
            rig.stills.send(still, to: own)
            rig.stills.finish(own)
            #expect(await wait(5, until: { log.widths == [200, 640, 640] }))
            await rest(); await rig.stage.settle()
            #expect(grounds.kinds == kinds && rig.stage.ground?.clear === ground.clear)
        }
    }

    @Test func aFrameWaitsBehindTheStillUntilTheServiceHasNothingBetter() async throws {
        for better in [true, false] {
            try await withDriveFilm(try Self.still(640)) { rig, own, log, _ in
                await tell(rig)
                rig.stills.send(try Self.frame(480), to: own)
                await rest()
                #expect(log.widths == [200, 640] && rig.stage.still?.width == 640)
                if better { rig.stills.send(try Self.still(960), to: own) }
                rig.stills.finish(own)
                #expect(await wait(5, until: { rig.stage.still?.width == (better ? 960 : 480) }))
                await rest()
                #expect(log.widths == [200, 640, better ? 960 : 480])
                // From now on it is a frame like any other: a change of the settings is a reason to ask.
                rig.session.attachedPreferences?.turnOffOnlinePosterMatching()
                if better { #expect(await wait(5, until: { log.widths.last == 200 })) }
                #expect(await wait(5, until: { rig.stills.asked.count == 3 }))
                #expect(log.widths == (better ? [200, 640, 960, 200] : [200, 640, 480]))
            }
        }
    }

    /// The film was left and comes back with its still, which the service is slower to give again than a frame it has at hand.
    @Test(arguments: [false, true]) func aFrameDoesNotTakeThePlaceOfTheStillOfAFilmThatComesBack(inMemory: Bool) async throws {
        try await withDriveFilm(try Self.still(640)) { rig, own, _, _ in
            let film = rig.stage.subject
            rig.stage.show(RoomSubject(id: "other", source: .pictures(still: nil, poster: try Self.image(200, 300))))
            #expect(await wait(5, until: { rig.stage.ground?.kind == .poster }))
            if inMemory { rig.stills.memory[own] = try Self.frame(480) }
            rig.stage.show(film)
            #expect(await wait(5, until: { rig.stills.asked.count == 2 && rig.stage.ground?.kind == .still }))
            rig.stills.send(try Self.frame(480), to: own)
            await rest()
            #expect(rig.stage.still?.width == 640)
            rig.stills.finish(own)
            await rest()
            #expect(rig.stage.still?.width == 640, "also when the service has nothing else")
            // Without the permission it may not stay.
            rig.session.attachedPreferences?.turnOffOnlinePosterMatching()
            #expect(await wait(5, until: { rig.stills.asked.count == 3 }))
            rig.stills.send(try Self.frame(480), to: own)
            #expect(await wait(5, until: { rig.stage.still?.width == 480 }))
        }
    }

    @Test func aCertainNoAfterTheNewsTakesTheStillBack() async throws {
        try await withDriveFilm(try Self.still(640)) { rig, own, log, _ in
            await tell(rig)
            rig.stills.send(try Self.frame(480), to: own)
            rig.stills.send(nil, to: own)
            rig.stills.finish(own)
            #expect(await wait(5, until: { rig.stage.ground?.kind == .poster && rig.stage.still == nil }))
            await rest()
            #expect(log.widths == [200, 640, 200])
        }
    }

    @Test func anAnswerWithoutAWordAfterTheNewsLeavesTheStillThere() async throws {
        try await withDriveFilm(try Self.still(640)) { rig, own, log, _ in
            await tell(rig)
            rig.stills.finish(own)
            await rest()
            #expect(log.widths == [200, 640] && rig.stage.still?.width == 640 && rig.stage.ground?.kind == .still)
            #expect(rig.stills.asked.count == 2 && !rig.provider.isWithoutStill(rig.stage.subject))
        }
    }

    @Test func newsWhileTheServiceIsAnsweringAsksOnceMoreAfterwards() async throws {
        for better in [true, false] {
            try await withDriveFilm(try Self.still(640)) { rig, own, log, _ in
                await tell(rig)
                rig.stills.send(try Self.frame(480), to: own)
                await rest()
                rig.stills.news.count += 1
                await rest()
                rig.stills.news.count += 1
                await rest()
                #expect(rig.stills.asked.count == 2 && rig.stills.ended.count == 1, "the question under way goes on")
                rig.stills.finish(own)
                #expect(await wait(5, until: { rig.stills.asked.count == 3 }))
                await rest()
                #expect(log.widths == [200, 640], "the frame waits for the last answer")
                if better { rig.stills.send(try Self.still(960), to: own) }
                rig.stills.finish(own)
                #expect(await wait(5, until: { rig.stage.still?.width == (better ? 960 : 480) }))
                await rest()
                #expect(log.widths == [200, 640, better ? 960 : 480] && rig.stills.asked.count == 3)
            }
        }
    }

    /// A change of another kind, which alone is no reason to ask while the film's own still stands there.
    @Test func aFrameThatIsHeldBackIsNotForgottenWhenSomethingElseChangesMeanwhile() async throws {
        let still = try Self.still(640)
        try await withDriveFilm(still) { rig, own, log, _ in
            await tell(rig)
            rig.stills.send(try Self.frame(480), to: own)
            await rest()
            // In memory: the still may be shown without the permission too, so it is not taken back.
            rig.stills.memory[own] = still
            rig.session.attachedPreferences?.turnOffOnlinePosterMatching()
            await rest()
            #expect(rig.stills.asked.count == 2)
            rig.stills.finish(own)
            #expect(await wait(5, until: { rig.stills.asked.count == 3 }))
            await rest()
            #expect(log.widths == [200, 640])
            rig.stills.finish(own)
            #expect(await wait(5, until: { log.widths == [200, 640, 480] }), "\(log.widths)")
        }
    }

    /// The service's stream may stay open after a permission was taken back; the still does not wait for its end.
    @Test func aPermissionOrAMatchThatGoesWhileTheServiceIsAskedAgainTakesTheStillAtOnce() async throws {
        for permission in [true, false] {
            try await withDriveFilm(try Self.still(640)) { rig, own, log, _ in
                await tell(rig)
                rig.stills.send(try Self.frame(480), to: own)
                await rest()
                if permission { rig.session.attachedPreferences?.turnOffOnlinePosterMatching() } else {
                    rig.session.home.posters.invalidate(key: try Self.query.titleKey)
                }
                #expect(await wait(5, until: { rig.stage.ground?.kind == .poster && rig.stage.still == nil }), "\(permission)")
                #expect(await wait(5, until: { rig.stills.asked.count == 3 }))
                rig.stills.finish(own)
                await rest()
                #expect(log.widths == [200, 640, 200], "\(permission): the frame of the former answer is not given either")
            }
        }
    }

    // MARK: The stored ground of a launch

    @Test func theStoredStillStaysUntilTheFilmsStillIsThereOrThereIsNone() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-room-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let geometry = RoomGeometry(size: CGSize(width: 118, height: 76), contentX: 21, scale: 1), soft = try #require(RoomStageTests.bitmap(59, 38))
        let stored = RoomGround(soft: soft, clear: soft, ink: RoomInk(hue: 0.6, saturation: 0.5, dark: true), geometry: geometry, kind: .still)
        try await with(poster: Self.image(200, 300)) { rig in
            let own = TitleStillSubject.home(rig.title)
            @MainActor func launch(of film: String?) async -> (stage: RoomStage, grounds: Grounds) {
                let archive = RoomGroundArchive(folder: folder), stage = RoomStage(archive: archive), grounds = Grounds()
                await archive.write(stored, stillOf: film)
                stage.provider = rig.provider
                stage.keepsLastGround = { true }
                stage.storedPatience = .seconds(600)
                stage.loadLastGround()
                stage.onGround = { ground, _ in grounds.kinds.append(ground.kind) }
                stage.setGeometry(geometry)
                stage.show(rig.home)
                return (stage, grounds)
            }
            // The same film: from the stored still to the still, without the poster in between.
            let same = await launch(of: rig.title.key)
            #expect(await wait(until: { same.stage.knownPicture(for: rig.title.key)?.kind == .poster && rig.stills.asked.count == 1 }))
            await rest(); await same.stage.settle()
            #expect(same.grounds.kinds.isEmpty && same.stage.lastGround != nil, "\(same.grounds.kinds)")
            rig.stills.send(try Self.still(640), to: own)
            #expect(await wait(5, until: { !same.grounds.kinds.isEmpty }))
            #expect(same.grounds.kinds == [.still])
            // Its own still is stored under the film's mark, which does not give the name away.
            #expect(await wait(10, until: { same.stage.archive.read()?.ink != stored.ink }))
            #expect(same.stage.archive.film() == RoomGroundArchive.mark(rig.title.key))
            #expect(!(try String(contentsOf: same.stage.archive.recordFile, encoding: .utf8)).contains("Harbor"))
            same.stage.reset()
            // There certainly is no still (any more): the poster.
            let none = await launch(of: rig.title.key)
            #expect(await wait(until: { rig.stills.asked.count == 2 }))
            await rest()
            #expect(none.grounds.kinds.isEmpty)
            rig.stills.send(nil, to: own)
            #expect(await wait(5, until: { none.grounds.kinds == [.poster] }))
            none.stage.reset()
        }
        // Nobody knows: the service ends without a word, or says nothing at all. The blurred picture stays for a while and not for good.
        for ends in [true, false] {
            try await with(poster: Self.image(200, 300)) { rig in
                let archive = RoomGroundArchive(folder: folder), stage = RoomStage(archive: archive)
                await archive.write(stored, stillOf: rig.title.key)
                stage.provider = rig.provider
                stage.keepsLastGround = { true }
                stage.storedPatience = .seconds(1)
                stage.loadLastGround()
                stage.setGeometry(geometry)
                stage.show(rig.home)
                #expect(await wait(until: { stage.knownPicture(for: rig.title.key)?.kind == .poster && rig.stills.asked.count == 1 }))
                if ends { rig.stills.finish(.home(rig.title)) }
                await rest()
                #expect(stage.ground == nil, "\(ends): it is waited for")
                #expect(await wait(5, until: { stage.ground?.kind == .poster }), "\(ends)")
                stage.reset()
            }
        }
        // Another film's still, or a stored poster, keeps nobody waiting.
        for film in ["another", nil] {
            try await with(poster: Self.image(200, 300)) { rig in
                let archive = RoomGroundArchive(folder: folder), stage = RoomStage(archive: archive)
                await archive.write(stored, stillOf: film)
                stage.provider = rig.provider
                stage.keepsLastGround = { true }
                stage.loadLastGround()
                stage.setGeometry(geometry)
                stage.show(rig.home)
                #expect(await wait(5, until: { stage.ground?.kind == .poster }))
                stage.reset()
            }
        }
    }

    @MainActor private final class Grounds { var kinds: [RoomPicture] = [] }

    /// The film before stays on the ground meanwhile: an empty room between it and the poster would be one change-over too many.
    @Test func aFilmThatCertainlyHasNoStillWaitsForItsPoster() async throws {
        for patience in [nil, Duration.milliseconds(200)] {
            try await with(patience: patience) { rig in
                let grounds = Grounds(), query = try Self.query, own = TitleStillSubject.drive(query)
                rig.stage.show(RoomSubject(id: "before", source: .pictures(still: try Self.image(320, 180), poster: nil)))
                #expect(await wait(until: { rig.stage.ground?.kind == .still }))
                rig.stage.onGround = { ground, changes in if changes { grounds.kinds.append(ground.kind) } }
                rig.stage.show(RoomSubject(id: "d", source: .drive(query, still: nil, poster: nil)))
                #expect(await wait(until: { rig.stills.asked.count == 1 }))
                rig.stills.send(nil, to: own)
                if patience == nil {
                    await rest()
                    #expect(grounds.kinds.isEmpty, "the poster is on its way: \(grounds.kinds)")
                    rig.stage.show(RoomSubject(id: "d", source: .drive(query, still: nil, poster: try Self.image(200, 300))))
                    #expect(await wait(5, until: { !grounds.kinds.isEmpty }))
                    #expect(grounds.kinds == [.poster])
                } else {
                    #expect(await wait(5, until: { grounds.kinds == [RoomPicture.none] }), "nor is it waited for without end")
                }
            }
        }
        // The posters have nothing more to say either. The time limit is far away, so it is not what empties the room.
        try await with(patience: .seconds(60)) { rig in
            let reader = Reader(rig.provider.updates(for: rig.home)); defer { reader.stop() }
            #expect(await wait(until: { rig.stills.asked.count == 1 }))
            rig.stills.send(nil, to: .home(rig.title))
            await rest()
            #expect(reader.widths.isEmpty)
            rig.session.home.posters.invalidate(key: rig.title.key)
            #expect(await wait(until: { rig.stills.asked.count == 2 }))
            await rest()
            #expect(reader.widths.isEmpty, "matched differently, but there was no still that could go")
            rig.session.home.posters.discardHistory()
            #expect(await wait(5, until: { reader.widths == [0] }))
        }
    }

    /// Where the permission was taken back the service's stream may stay open for good.
    @Test func aStreamThatNeverAnswersEmptiesTheRoomAfterAWhileAndIsStillHeardLater() async throws {
        try await with(patience: .milliseconds(80)) { rig in
            rig.stage.show(RoomSubject(id: "before", source: .pictures(still: try Self.image(320, 180), poster: nil)))
            #expect(await wait(until: { rig.stage.ground?.kind == .still }))
            rig.stage.show(rig.home)
            #expect(await wait(5, until: { rig.stage.ground?.kind == RoomPicture.none }))
            #expect(rig.stills.ended.isEmpty)
            rig.stills.send(try Self.still(640), to: .home(rig.title))
            #expect(await wait(5, until: { rig.stage.ground?.kind == .still && rig.stage.still?.width == 640 }))
        }
    }

    @Test func aStreamThatEndsWithoutAnAnswerIsNotACertainNo() async throws {
        try await with { rig in
            let subject = RoomSubject(id: "d", source: .drive(try Self.query, still: nil, poster: nil))
            let reader = Reader(rig.provider.updates(for: subject)); defer { reader.stop() }
            #expect(await wait(until: { rig.stills.asked.count == 1 }))
            rig.stills.finish(.drive(try Self.query))
            await rest()
            #expect(reader.widths.isEmpty, "one place could not be asked: \(reader.widths)")
        }
        try await with(patience: .milliseconds(80)) { rig in
            let subject = RoomSubject(id: "d", source: .drive(try Self.query, still: nil, poster: nil))
            let reader = Reader(rig.provider.updates(for: subject)); defer { reader.stop() }
            #expect(await wait(until: { rig.stills.asked.count == 1 }))
            rig.stills.finish(.drive(try Self.query))
            #expect(await wait(5, until: { reader.widths == [0] }), "\(reader.widths)")
        }
    }

    // MARK: Another film, and a passive library

    @Test func theFilmBeforeWritesNothingMore() async throws {
        try await with(poster: Self.image(200, 300)) { rig in
            let next = TitleStillSubject.drive(try Self.query)
            rig.stage.show(rig.home)
            #expect(await wait(until: { rig.stills.asked.count == 1 }))
            rig.stage.show(RoomSubject(id: "next", source: .drive(try Self.query, still: nil, poster: nil)))
            rig.stills.send(try Self.still(640), to: .home(rig.title))
            #expect(await wait(until: { rig.stills.ended == [.home(rig.title)] }), "its stream is closed")
            rig.stills.send(try Self.still(960), to: next)
            #expect(await wait(until: { rig.stage.still?.width == 960 }))
            await rest()
            #expect(rig.stage.still?.width == 960 && rig.stage.knownPicture(for: rig.title.key)?.kind != .still)
        }
    }

    @Test func aPassiveLibraryIsNotAskedForStills() async throws {
        try await with(poster: Self.image(200, 300), isPassive: true) { rig in
            let subjects = [rig.home, RoomSubject(id: "d", source: .drive(try Self.query, still: nil, poster: try Self.image(210, 300))),
                            RoomSubject(id: "c", source: .chart(Self.chart(), poster: try Self.image(220, 300))),
                            RoomSubject(id: "s", source: .server(UUID(), try Self.item(), poster: nil))]
            for subject in subjects { if let own = subject.source.stillSubject { rig.stills.memory[own] = try Self.still(640) } }
            var readers: [Reader] = []
            defer { readers.forEach { $0.stop() } }
            #expect(subjects.map { rig.provider.cached($0)?.image.width } == [200, 210, 220, nil])
            for subject in subjects { readers.append(Reader(rig.provider.updates(for: subject))) }
            let small = Reader(rig.provider.stills(for: rig.home))
            #expect(await wait(until: { small.isOver && readers.allSatisfy { !$0.widths.isEmpty } }))
            #expect(readers.map(\.widths) == [[200], [210], [220], [0]] && small.widths.isEmpty)
            #expect(rig.stills.lookups == 0 && rig.stills.asked.isEmpty)
            // The same calls do ask once the library is a real one.
            rig.session.home.posters.isPassive = false
            #expect(rig.provider.cached(rig.home)?.image.width == 640 && rig.stills.lookups == 1)
        }
    }

    // MARK: Drives, charts and servers

    @Test func thePicturesThePageHoldsStandThereUntilTheStillComes() async throws {
        try await with { rig in
            let server = UUID(), poster = try Self.image(200, 300), frame = try Self.image(320, 180)
            let subjects: [(RoomSubject.Source, TitleStillSubject, Int)] = [
                (.drive(try Self.query, still: frame, poster: poster), .drive(try Self.query), 320),
                (.chart(Self.chart(), poster: poster), .chart(Self.chart()), 200),
                (.server(server, try Self.item(), poster: poster), .server(server, try Self.item()), 200)]
            for (index, (source, own, held)) in subjects.enumerated() {
                let subject = RoomSubject(id: "\(index)", source: source)
                rig.stage.show(subject)
                #expect(rig.stage.knownPicture(for: subject.id)?.image.width == held, "\(index): in the first frame")
                #expect(await wait(until: { rig.stills.asked.count == index + 1 }))
                #expect(rig.stills.asked.last == own)
                rig.stills.send(try Self.still(640), to: own)
                #expect(await wait(until: { rig.stage.still?.width == 640 }), "\(index)")
            }
            // The row's own small picture is read again: the large one stays, and the film is the same.
            rig.stage.show(RoomSubject(id: "0", source: .drive(try Self.query, still: try Self.image(330, 180), poster: poster)))
            await rest()
            #expect(rig.stage.still?.width == 640)
        }
    }

    @Test func aFilmIsAskedForAgainOnlyWhenItOrItsPictureIsAnotherOne() throws {
        let poster = try Self.image(200, 300), other = try Self.image(200, 300), server = UUID(), query = try Self.query
        let film = try #require(DriveLookupQuery(parsed: MediaTitleParser.parse(url: URL(fileURLWithPath: "/fixture/Copper Hills (2014).mkv")), kind: .film))
        typealias Source = RoomSubject.Source
        #expect(Source.drive(query, still: nil, poster: poster) == .drive(query, still: nil, poster: poster))
        #expect(Source.drive(query, still: nil, poster: poster) != .drive(query, still: nil, poster: other))
        #expect(Source.drive(query, still: poster, poster: nil) != .drive(query, still: other, poster: nil))
        #expect(Source.drive(query, still: nil, poster: nil) != .drive(film, still: nil, poster: nil))
        #expect(Source.chart(Self.chart(score: 7), poster: poster) == .chart(Self.chart(score: 8), poster: poster), "a new score is no other film")
        #expect(Source.chart(Self.chart(), poster: poster) != .chart(Self.chart("/b.jpg"), poster: poster))
        #expect(Source.chart(Self.chart(), poster: poster) != .chart(Self.chart(), poster: other))
        #expect(Source.server(server, try Self.item(position: 1), poster: poster) == .server(server, try Self.item(position: 2), poster: poster), "nor is watching it")
        #expect(Source.server(server, try Self.item(), poster: poster) != .server(server, try Self.item(tag: "t2"), poster: poster))
        #expect(Source.server(server, try Self.item(), poster: poster) != .server(UUID(), try Self.item(), poster: poster))
        #expect(Source.server(server, try Self.item(), poster: poster) != .server(server, try Self.item(), poster: other))
    }

    // MARK: What goes into the film with the camera

    @Test func theFilmOpensWithThePictureThatStandsOnTheGround() async throws {
        try await with { rig in
            let url = rig.title.resumeItem.url, first = try Self.still(640)
            rig.stills.memory[.home(rig.title)] = first
            rig.stage.show(rig.home)
            await rig.stage.settle()
            #expect(rig.stage.ground?.kind == .still)
            #expect(rig.session.roomCue(for: url).still === first.image.cgImage(forProposedRect: nil, context: nil, hints: nil))
            // A better one has come and its ground is not made yet: the one that is seen goes in.
            let make = rig.stage.maker, gate = Gate()
            rig.stage.maker = { image, kind, geometry in gate.pass(); return make(image, kind, geometry) }
            #expect(await wait(until: { rig.stills.asked.count == 1 }))
            rig.stills.send(try Self.still(960), to: .home(rig.title))
            #expect(await wait(until: { rig.stage.knownPicture(for: rig.title.key)?.image.width == 960 }))
            #expect(rig.session.roomCue(for: url).still?.width == 640)
            gate.open()
            await rig.stage.settle()
            #expect(rig.session.roomCue(for: url).still?.width == 960)
        }
    }

    /// The film was on the ground as a poster; its still has come into memory since (its card asked for it), while another film stands there.
    @Test func aFilmThatIsNotOnTheGroundOpensWithItsStillFromMemory() async throws {
        try await with(poster: Self.image(200, 300)) { rig in
            rig.stage.show(rig.home)
            #expect(await wait(until: { rig.stage.knownPicture(for: rig.title.key)?.kind == .poster }))
            rig.stage.show(RoomSubject(id: "other", source: .pictures(still: try Self.image(320, 180), poster: nil)))
            #expect(rig.session.roomCue(for: rig.title.resumeItem.url).still == nil)
            rig.stills.memory[.home(rig.title)] = try Self.still(640)
            #expect(rig.session.roomCue(for: rig.title.resumeItem.url).still?.width == 640)
        }
    }

    /// Holds the makers of grounds back until it is opened, for five seconds at most.
    private final class Gate: @unchecked Sendable {
        private let semaphore = DispatchSemaphore(value: 0)
        func pass() { if semaphore.wait(timeout: .now() + 5) == .success { semaphore.signal() } }
        func open() { semaphore.signal() }
    }

    // MARK: Memory

    @Test func theRoomKeepsThePicturesOfThreeFilms() async throws {
        try await with { rig in
            weak var first: CGImage?
            for index in 0..<4 {
                try autoreleasepool {
                    let query = try #require(DriveLookupQuery(parsed: MediaTitleParser.parse(url: URL(fileURLWithPath: "/fixture/Harbor Lights \(index) (2021).mkv")), kind: .film))
                    let still = try Self.still(640 + index * 16)
                    rig.stills.memory = [.drive(query): still]
                    if index == 0 { first = still.image.cgImage(forProposedRect: nil, context: nil, hints: nil) }
                    rig.stage.show(RoomSubject(id: "\(index)", source: .drive(query, still: nil, poster: nil)))
                }
                await rig.stage.settle()
            }
            #expect((0..<4).map { rig.stage.knownPicture(for: "\($0)") != nil } == [false, true, true, true])
            rig.stills.memory = [:]
            #expect(await wait(5, until: { autoreleasepool { first == nil } }), "nothing else holds the large bitmap")
        }
    }

    private static func pixels(_ image: NSImage?) -> [Int] {
        image?.cgImage(forProposedRect: nil, context: nil, hints: nil).map { [$0.width, $0.height] } ?? []
    }

    @Test func aCardsPictureIsTwiceItsSizeAndKept() async throws {
        let images = HomeStillImages(), large = try #require(RoomStageTests.bitmap(2400, 1350))
        let made = try #require(await images.image(of: large, for: "a", pixelWidth: 472))
        #expect(Self.pixels(made) == [472, 266])
        #expect(images.image(for: "a") === made && images.image(for: "b") == nil)
        #expect(await images.image(of: large, for: "a", pixelWidth: 472) === made, "the same picture is not made again")
        #expect(Self.pixels(await images.image(of: large, for: "a", pixelWidth: 560)) == [560, 315], "the window has larger cards now")
        let other = try #require(RoomStageTests.bitmap(1920, 800))
        let wide = try #require(await images.image(of: other, for: "a", pixelWidth: 472))
        #expect(Self.pixels(wide) == [472, 266] && images.image(for: "a") === wide)
        // A picture that is smaller than the card is not blown up.
        let square = try #require(RoomStageTests.bitmap(320, 240)), small = try #require(HomeStillImages.scaled(square, pixelWidth: 472))
        #expect(small.width == 320 && small.height == 180)
        for index in 0..<HomeStillImages.limit { _ = await images.image(of: other, for: "\(index)", pixelWidth: 32) }
        #expect(images.image(for: "a") == nil && images.image(for: "0") != nil, "only so many are kept")
        images.removeAll()
        #expect(images.image(for: "0") == nil)
    }

    @Test func aClearedHistoryTakesTheCardsPicturesToo() async throws {
        try await with { rig in
            let images = HomeStillImages.of(rig.provider)
            _ = await images.image(of: try #require(RoomStageTests.bitmap(640, 360)), for: "a", pixelWidth: 472)
            #expect(HomeStillImages.of(rig.provider).image(for: "a") != nil)
            rig.stage.forgetLastGround()
            #expect(images.image(for: "a") == nil)
        }
    }
}

extension DriveStubSerial {
/// The stage on the session's own stills service.
@Suite("The stills on the ground, from the service", .serialized)
@MainActor struct RoomPictureStillsServiceTests {
    @Test func theGroundTakesTheStillOfAMediaServerThatIsSignedInLater() async throws {
        let library = try HomeLibraryRig(label: "room-stills-server")
        let prefs = FlayerPreferencesStore(fileURL: library.root.appendingPathComponent("prefs.json"), mediaServerTokens: MemoryMediaServerTokenStore())
        let controller = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                             playlist: PlaylistStore(fileURL: library.root.appendingPathComponent("queue.json")),
                                             library: library.library, installsCommandRuntime: false)
        let session = FlayerSession(controller: controller), stage = session.ui.stage
        defer { stage.reset(); session.home.model.reader.close(); controller.close(); library.finish() }
        session.attachedPreferences = prefs
        session.home = FlayerHomeService(library: library.library, preferences: prefs, online: nil, builder: HomeFixtures.builder,
                                         drives: RemoteDriveRegistry(), isPassive: false)
        await session.home.settled()
        let account = MediaServerAccount(kind: .jellyfin, name: "Fixture", baseURL: try #require(URL(string: "https://media.invalid")),
                                         userName: "sample", userID: "user01", serverID: "server01")
        let client = MediaServerClient(account: account, tokens: MemoryMediaServerTokenStore([account.keychainAccount: MockMediaServer.token]),
                                       deviceID: "sample", configuration: DriveStubProtocol.configuration)
        let environment = NASBrowserEnvironment(mounter: NetFSShareMounter(), playlist: controller.playlist, open: { _ in },
            openItem: { _, _ in }, loadSubtitle: { _ in }, makeClient: { _ in client }, probe: { _ in throw CancellationError() },
            dismiss: {}, mountedVolumes: { [] }, drives: { [] })
        let browser = NASBrowserState(environment: environment, services: .init(
            listing: FakeDriveListing(), watch: FakeDriveWatchStore(), pictures: GeneratedOnlyDrivePictureService(), lookup: NoDriveOnlineLookup()))
        let picture = ArtworkTestSupport.flatJPEG(width: 1280, height: 720)
        DriveStubProtocol.install { request in
            if request.url?.path.hasSuffix("/Images/Backdrop/0") == true { return .init(body: picture, headers: ["Content-Type": "image/jpeg"]) }
            return .init(body: Data(#"{"Items":[],"TotalRecordCount":0,"StartIndex":0}"#.utf8), headers: ["Content-Type": "application/json"])
        }
        let item = try JSONDecoder().decode(MediaServerItem.self, from: Data(#"{"Id":"movie01","Name":"Harbor Lights","Type":"Movie","BackdropImageTags":["tag01"]}"#.utf8))
        let bitmap = try #require(RoomStageTests.bitmap(200, 300)), poster = NSImage(cgImage: bitmap, size: NSSize(width: 200, height: 300))
        stage.setGeometry(RoomGeometry(size: CGSize(width: 118, height: 76), contentX: 21, scale: 1))
        stage.show(RoomSubject(id: "film", source: .server(account.id, item, poster: poster)))
        #expect(await wait(until: { stage.ground?.kind == .poster }))
        try? await Task.sleep(for: .milliseconds(120))
        #expect(stage.still == nil && DriveStubProtocol.requests.isEmpty)
        session.driveBrowser = browser
        browser.selectServer(account)
        #expect(await wait(until: { stage.ground?.kind == .still && stage.still?.width == 1280 }))
        #expect(DriveStubProtocol.requests.filter { $0.url?.path.hasSuffix("/Images/Backdrop/0") == true }.count == 1)
    }
}
}
