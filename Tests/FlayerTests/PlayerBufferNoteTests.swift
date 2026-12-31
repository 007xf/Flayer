import AppKit
import SwiftUI
import Testing
@testable import Flayer

@Suite("What is said while the player waits for data", .serialized)
@MainActor struct PlayerBufferNoteTests {
    @Test func theSpeedGivesWayToTheWaitAfterThreeSeconds() {
        #expect(PlayerBufferWord.of(bytesPerSecond: 2_000_000, quiet: nil) == .speed(FlayerFileFacts.speed(2_000_000)))
        #expect(PlayerBufferWord.of(bytesPerSecond: 2_000_000, quiet: 3) == .speed(FlayerFileFacts.speed(2_000_000)))
        // Whatever number is left over from before.
        #expect(PlayerBufferWord.of(bytesPerSecond: 2_000_000, quiet: 3.1) == .quiet(FL("暂时没有收到数据 · 已等 \(3) 秒"))) // l10n-ignore
        #expect(PlayerBufferWord.of(bytesPerSecond: 0, quiet: 12.9) == .quiet(FL("暂时没有收到数据 · 已等 \(12) 秒"))) // l10n-ignore
        #expect(PlayerBufferWord.of(bytesPerSecond: nil, quiet: 59.9)?.text == FL("暂时没有收到数据 · 已等 \(59) 秒")) // l10n-ignore
        #expect(PlayerBufferWord.of(bytesPerSecond: nil, quiet: 150)?.text == FL("暂时没有收到数据 · 已等 \(2) 分钟")) // l10n-ignore
    }

    @Test func nothingIsSaidThatIsNotKnown() {
        for speed in [nil, 0, 0.4] as [Double?] { for quiet in [nil, 0, 2.9] as [TimeInterval?] { #expect(PlayerBufferWord.of(bytesPerSecond: speed, quiet: quiet) == nil) } }
    }

    /// A route without a cache of its own takes its speed back after two seconds: the last one stays until the sentence comes, and the line is never empty between.
    @Test func theSpeedStaysUntilTheSentence() {
        let memory = PlayerBufferMemory(), speed = PlayerBufferWord.speed(FlayerFileFacts.speed(2_000_000))
        #expect(memory.word(bytesPerSecond: nil, quiet: 1, now: 9) == nil, "none is known yet")
        #expect(memory.word(bytesPerSecond: 2_000_000, quiet: nil, now: 10) == speed)
        #expect(memory.word(bytesPerSecond: nil, quiet: 2.1, now: 12.1) == speed)
        #expect(memory.word(bytesPerSecond: nil, quiet: 3.1, now: 13.1)?.isQuiet == true)
        #expect(memory.word(bytesPerSecond: nil, quiet: nil, now: 14) == nil, "a new wait has no speed yet")
        #expect(memory.word(bytesPerSecond: nil, quiet: 1, now: 60) == nil, "an old one does not come back")
    }

    /// The wait is counted from its first whole second, and a jump on the time line starts the count again: the line does not go empty and then back to the old speed.
    @Test func aSpeedThatWentAwayDoesNotComeBack() {
        let memory = PlayerBufferMemory()
        var shown: [Bool] = []
        for (now, speed, quiet) in [(10, 2_000_000, nil), (11, nil, nil), (12, 0, nil), (13, nil, 1), (14.5, nil, 2), (15.5, nil, 3), (16.5, nil, 4)] as [(Double, Double?, Double?)] {
            shown.append(memory.word(bytesPerSecond: speed, quiet: quiet, now: now).map { !$0.isQuiet } ?? false)
        }
        #expect(shown == [true, true, true, true, false, false, false])
    }

    /// A number that freezes, with nothing to say since when.
    @Test func aSpeedThatStandsStillIsNotShownForLong() {
        let memory = PlayerBufferMemory()
        #expect(memory.word(bytesPerSecond: 2_000_000, quiet: nil, now: 10) != nil && memory.word(bytesPerSecond: 2_000_001, quiet: nil, now: 20) != nil)
        #expect(memory.word(bytesPerSecond: 2_000_001, quiet: nil, now: 23) != nil && memory.word(bytesPerSecond: 2_000_001, quiet: nil, now: 24.5) == nil)
        #expect(memory.word(bytesPerSecond: 1_900_000, quiet: nil, now: 25) != nil, "it moves again")
    }

    /// The spinner and the word above do not move when the line comes, and the sentence of every language stays in its column.
    @Test func theLineKeepsItsPlace() async throws {
        let fixture = try PlayerChromeFixture(), session = fixture.session
        defer { withExtendedLifetime(fixture) {} }
        func height(_ speed: Double?, _ quiet: TimeInterval?, waited: TimeInterval? = nil) async -> CGFloat {
            session.ui.snapshotBufferWord = waited.map(PlayerBufferWord.waited) ?? PlayerBufferWord.of(bytesPerSecond: speed, quiet: quiet)
            let stage = await RoomPageStage(PlayerBufferNote(session: session).flayerLayoutProbe("note"), size: CGSize(width: 640, height: 200))
            defer { stage.close() }
            let place = stage.frames["note"] ?? .zero
            #expect(place.width <= RoomMetrics.playerMessageWidth && place.minX >= 0)
            return place.height
        }
        let empty = await height(nil, nil), speed = await height(2_000_000, nil), wait = await height(0, 12), unknown = await height(nil, nil, waited: 12)
        #expect(empty > 0 && empty == speed && speed == wait && wait == unknown, "\(empty) \(speed) \(wait) \(unknown)")
        for language in FlayerL10n.Language.allCases {
            await FlayerL10n.$override.withValue(language) {
                let heights = [await height(nil, nil), await height(2_000_000, nil), await height(0, 47), await height(nil, nil, waited: 47)]
                #expect(Set(heights).count == 1, "\(language) \(heights)")
            }
        }
    }

    /// Beside an open list, in the narrowest window that still shows it and at the largest text, the sentence needs two lines in most languages. Their room is
    /// there from the start: the words above stand where they stood, and the sentence is whole. That of an unknown wait is short and keeps to one.
    @Test(arguments: FlayerL10n.Language.allCases) func theWordsAboveStandStillInTheNarrowestPlaceAtTheLargestText(language: FlayerL10n.Language) async throws {
        let scale: CGFloat = 1.5, least = RoomMetrics.playerMessageRoom - RoomMetrics.playerMargin * 2
        let size = CGSize(width: ceil(PlayerListLayer.column(scale: scale, window: 4_000) + RoomMetrics.playerMessageRoom), height: 700)
        try await FlayerL10n.$override.withValue(language) {
            let fixture = try PlayerChromeFixture(), session = fixture.session
            defer { withExtendedLifetime(fixture) {} }
            session.controller.adoptOpenedItemForTesting(MediaSource(url: URL(fileURLWithPath: "/fixture/a.mkv")))
            session.model.media = .init(title: "fixture", isAudioOnly: false, width: 1920, height: 1080, engine: .mpv, renderer: "fixture")
            session.ui.inspectorTab = .info
            session.ui.inspectorVisible = true
            for phase: FlayerPhase in [.loading, .buffering(progress: nil)] {
                session.model.phase = phase
                var places: [CGRect] = [], oneLine: CGFloat = 0
                for word in [nil, .of(bytesPerSecond: 42_000, quiet: nil), .of(bytesPerSecond: nil, quiet: 7), .of(bytesPerSecond: nil, quiet: 47),
                             .of(bytesPerSecond: nil, quiet: 59 * 60 + 30), .waited(for: 47), .waited(for: 59 * 60 + 30)] as [PlayerBufferWord?] {
                    session.ui.snapshotBufferWord = word
                    let stage = await RoomPageStage(PlayerChromeView(session: session), size: size, textScale: scale)
                    defer { stage.close() }
                    #expect(stage.frames["player.inspector"] != nil)
                    places.append(try #require(stage.frames["player.center.title"], "\(language) \(phase)"))
                    guard let word else { continue }
                    let line = try #require(stage.frames["player.center.buffer"]), row = try #require(stage.frames["player.transport.line"])
                    #expect(line.width <= least + 0.5 && line.maxX <= RoomMetrics.playerMessageRoom && line.maxY <= row.minY, "\(language) \(phase): \(line)")
                    let whole = await RoomPageStage(Text(word.text).flayerFont(.time).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                        .flayerLayoutProbe("whole").frame(width: least), size: CGSize(width: least, height: 300), textScale: scale)
                    defer { whole.close() }
                    #expect(abs(line.height - (whole.frames["whole"]?.height ?? 0)) < 0.5, "\(language) \(phase): \(line) of \(String(describing: whole.frames["whole"]))")
                    if word.kind == .speed { oneLine = line.height }
                    if word.kind == .waited { #expect(abs(line.height - oneLine) < 0.5, "\(language) \(phase): \(word.text)") }
                }
                #expect(places.allSatisfy { $0 == places[0] }, "\(language) \(phase) \(places)")
            }
        }
    }

    // MARK: What nothing measures

    /// By the clock of the Mac, as the viewer sees it: before the engine has the film, a film that comes without the cache, one of the system engine, a broadcast
    /// that has no picture yet, and another clarity. None of them has a reading, and none leaves the line empty.
    @Test func whatNothingMeasuresIsNotLeftEmpty() async throws {
        var fixtures: [PlayerChromeFixture] = [], stages: [(name: String, stage: RoomPageStage)] = []
        defer { for (_, stage) in stages { stage.close() }; withExtendedLifetime(fixtures) {} }
        func show(_ name: String, engine: FlayerEngineKind = .mpv, _ phase: FlayerPhase, _ change: (FlayerSession) -> Void = { _ in }) async throws {
            let fixture = try PlayerChromeFixture(), session = fixture.session
            fixtures.append(fixture)
            session.controller.adoptOpenedItemForTesting(MediaSource(url: URL(string: "https://fixture.invalid/a.mkv")!))
            session.model.media = .init(title: "fixture", isAudioOnly: false, width: 1920, height: 1080, engine: engine, renderer: "fixture")
            session.model.engine = engine
            session.controller.webQuality.playsAfterSwitch = true
            change(session)
            session.model.phase = phase
            stages.append((name, await RoomPageStage(CenterIndicatorView(session: session), size: CGSize(width: 1180, height: 700))))
        }
        try await show("before the engine", .opening(.probingMedia))
        try await show("without the cache", .loading) {
            $0.bufferStatus.begin(generation: $0.controller.generation, fileSizeBytes: nil, durationSeconds: nil, usesRemoteCache: false, isPersistentCache: false)
        }
        try await show("system engine", engine: .avfoundation, .buffering(progress: nil)) { $0.controller.firstFrame.mark($0.controller.generation) }
        try await show("broadcast", .playing) {
            $0.model.live = FlayerLiveState(platform: .init(id: "fixture", displayName: "Fixture", brandColorHex: 0), roomID: "room", roomTitle: "fixture")
        }
        try await show("another clarity", .buffering(progress: nil)) { $0.controller.webQuality.isSwitching = true }
        for (name, stage) in stages { #expect(stage.frames["player.center.title"] != nil, "\(name)") }
        for (name, stage) in stages {
            // The line looks at itself once a second and stays empty for the first three, which is nearly as long as one `until`.
            var came = false
            for _ in 0..<3 where !came { came = await stage.until { stage.frames["player.center.buffer"] != nil } }
            #expect(came, "\(name)")
        }
    }

    // MARK: How long the viewer has been waiting

    /// Where a film comes from: through Flayer's cache, straight to mpv, to the system engine, or as a broadcast.
    enum Source: String, CaseIterable, Sendable { case cache, direct, system, broadcast }

    /// The time of a test. Who asks for it holds it: the player of a test may live longer than the test, and its meter may still ask then.
    @MainActor private final class Clock {
        var now: TimeInterval
        init(_ now: TimeInterval) { self.now = now }
    }

    /// A player with a clock of its own. The line is looked at once a second, as it looks at itself, and the memory is told of each state as the window tells it.
    /// `close()` ends it with its test: the beat of its meter sleeps for ten minutes and must not wake in the middle of another one.
    @MainActor private final class Viewer {
        enum Reading { case nothing, silence, speed }
        let fixture: PlayerChromeFixture
        private(set) var source: Source
        var session: FlayerSession { fixture.session }
        var status: PlaybackBufferState { session.bufferStatus }
        /// What the meter hears of the film once the engine has it.
        var reading = Reading.nothing
        private let clock = Clock(1_000)
        private var heard: TimeInterval = 1_000, bytes: Int64 = 0, sequence: UInt64 = 0

        init(_ source: Source) throws {
            fixture = try PlayerChromeFixture()
            self.source = source
            session.ui.bufferMemory.clock = { [clock] in clock.now }
            status.useClock { [clock] in clock.now }
            status.readBeatSleep = { try await Task.sleep(for: .seconds(600)) }
            open()
        }

        func close() {
            status.reset()
            session.ui.bufferMemory.clock = { ProcessInfo.processInfo.systemUptime }
            status.useClock { ProcessInfo.processInfo.systemUptime }
        }

        /// Another film, or the same one again.
        func open(toPlay: Bool = true) {
            session.controller.close()
            session.controller.adoptOpenedItemForTesting(MediaSource(url: URL(string: "https://fixture.invalid/a.mkv")!))
            session.model.engine = source == .system ? .avfoundation : .mpv
            session.model.live = source != .broadcast ? nil
                : FlayerLiveState(platform: .init(id: "fixture", displayName: "Fixture", brandColorHex: 0), roomID: "room", roomTitle: "fixture")
            session.controller.webQuality.playsAfterSwitch = toPlay
            reading = .nothing
        }

        /// From now on the meter is that of this film. For the system engine there is none.
        func engineBegins() {
            guard source != .system else { return }
            status.begin(generation: session.controller.generation, fileSizeBytes: nil, durationSeconds: nil, usesRemoteCache: source == .cache, isPersistentCache: false)
            status.configureReadMeter(enabled: true, fetcher: nil, byteCacheRoute: source == .cache)
        }

        /// The engine has failed on the way, and the film is opened once more: at a fresh address, without the cache or with another engine.
        func engineGivesUp(for next: Source) {
            become(.failed(FlayerError(category: .network, message: "fixture")))
            status.reset()
            reading = .nothing
            source = next
            session.model.engine = next == .system ? .avfoundation : .mpv
            become(.opening(.startingPlayback))
        }

        /// The meter begins anew with another stream of the film.
        func engineHasAnotherStream() {
            reading = .nothing
            if source != .system { status.configureReadMeter(enabled: true, fetcher: nil, localURL: URL(string: "https://fixture.invalid/\(UUID().uuidString)")) }
        }

        func become(_ phase: FlayerPhase, plays: Bool? = nil, switching: Bool? = nil, stage: PlaybackItemState.Stage? = nil) {
            session.model.phase = phase
            if let stage { session.controller.item.setStage(stage) }
            if let plays { session.controller.webQuality.playsAfterSwitch = plays }
            if let switching { session.controller.webQuality.isSwitching = switching }
            PlayerStreamObserver.tell(session)
        }

        func showPicture() { session.controller.firstFrame.mark(session.controller.generation); PlayerStreamObserver.tell(session) }

        /// Time goes by without the line on the screen.
        func pass(to second: TimeInterval) { clock.now = 1_000 + second; PlayerStreamObserver.tell(session) }

        /// What the line says after so many seconds, looked at every second until then.
        @discardableResult func line(at second: TimeInterval) -> PlayerBufferWord? {
            while clock.now + 1 < 1_000 + second { clock.now += 1; _ = look() }
            clock.now = 1_000 + second
            return look()
        }

        private func look() -> PlayerBufferWord? {
            if status.generation == session.controller.generation { read() }
            PlayerStreamObserver.tell(session)
            return PlayerBufferNote.word(in: session)
        }

        private func read() {
            if reading == .speed { bytes += 1_000; heard = clock.now }
            let phase = session.model.phase, told = source != .cache && reading != .nothing, opens = !session.controller.firstFramePresented
            var buffers = false
            if case .buffering = phase { buffers = true }
            // As the player tells it: of what loads or plays, only a film before its first picture is paused for the meter. A broadcast is read on.
            let isPaused = phase == .paused || source != .broadcast && opens && !session.controller.webQuality.playsAfterSwitch
            status.updateMPV(generation: session.controller.generation, forwardBytes: told ? bytes : nil, cacheSeconds: nil,
                             rawInputBytesPerSecond: told ? 2_000_000 + Double(bytes) : nil, cacheSpeedBytesPerSecond: nil, fileSizeBytes: nil, durationSeconds: nil,
                             videoBitrate: nil, audioBitrate: nil, isBuffering: buffers, cacheEOF: false, playbackPaused: isPaused,
                             playbackLoading: phase == .loading || source != .broadcast && opens)
            guard source == .cache, reading != .nothing else { return }
            sequence += 1
            status.updateRemoteCache(generation: session.controller.generation, measurement: .init(sequence: sequence, bytesPerSecond: reading == .speed ? 2_000_000 : 0,
                                                                                                   waitingSince: reading == .silence ? heard : nil))
        }
    }

    private static let buffering = FlayerPhase.buffering(progress: nil)
    private func waited(_ seconds: TimeInterval) -> PlayerBufferWord { .waited(for: seconds) }
    private func silence(_ seconds: TimeInterval) -> PlayerBufferWord? { .of(bytesPerSecond: nil, quiet: seconds) }

    /// The sentence for a wait of which only the time is known. It does not say that nothing comes, and the number stays with its unit.
    @Test func theWaitIsToldInSecondsAndThenInMinutes() {
        func plain(_ text: String) -> String { text.replacingOccurrences(of: "\u{00A0}", with: " ").replacingOccurrences(of: "\u{2060}", with: "") }
        for (time, text) in [(3.9, "已等 3 秒"), (59.9, "已等 59 秒"), (60, "已等 1 分钟"), (150, "已等 2 分钟")] as [(TimeInterval, String)] { // l10n-ignore
            let word = FlayerL10n.$override.withValue(.zhHans) { waited(time) }
            #expect(word.kind == .waited && plain(word.text) == text, "\(word)")
        }
        for language in FlayerL10n.Language.allCases {
            FlayerL10n.$override.withValue(language) {
                let seconds = waited(47).text, minutes = waited(47 * 60).text, silent = silence(47)?.text
                #expect(Set([seconds, minutes, silent]).count == 3 && seconds.contains("47") && minutes.contains("47"), "\(language)")
                for text in [seconds, minutes] {
                    #expect(text.range(of: "[0-9]++(?![\u{00A0}\u{2060}])", options: .regularExpression) == nil, "\(language): \(text)")
                }
            }
        }
        #expect(Set([PlayerBufferWord.of(bytesPerSecond: 42_000, quiet: nil), silence(7), waited(7)].map { $0?.kind }).count == 3, "each fades into the other")
    }

    /// Every source, through every step of an opening: one count from the first card to the first picture, whatever the card is called. It says nothing of the drive.
    @Test(arguments: Source.allCases) func anOpeningThatNothingMeasuresSaysHowLongItTakes(source: Source) throws {
        let viewer = try Viewer(source)
        defer { viewer.close() }
        viewer.become(.opening(.probingMedia))
        #expect(viewer.line(at: 0) == nil && viewer.line(at: 3) == nil && viewer.line(at: 4) == waited(4))
        viewer.become(.opening(.startingPlayback))
        #expect(viewer.line(at: 20) == waited(20))
        viewer.engineBegins()
        #expect(viewer.line(at: 21) == waited(21))
        viewer.become(.loading)
        #expect(viewer.line(at: 45) == waited(45))
        viewer.become(.playing)
        #expect(viewer.line(at: 61) == waited(61))
        viewer.become(Self.buffering)
        #expect(viewer.line(at: 125) == waited(125))
        viewer.showPicture()
        #expect(viewer.line(at: 130) == waited(130), "it still buffers")
        #expect(!viewer.session.ui.bufferMemory.isSlow(now: 1_130), "an unknown wait is not a slow drive")
    }

    /// The steps to the first picture in which something may be read. A broadcast that is called playing: `aBroadcastWithoutAPictureWhoseDataStops`.
    nonisolated private static let readings: [(Source, FlayerPhase)] = [
        (.cache, .loading), (.cache, .playing), (.cache, .buffering(progress: nil)), (.direct, .loading), (.direct, .playing), (.direct, .buffering(progress: nil)),
        (.broadcast, .loading), (.broadcast, .buffering(progress: nil)),
    ]

    /// What is known goes first, in the words and with the numbers it had before. When it goes away the count has not begun anew.
    @Test(arguments: readings) func aReadingGoesFirstAndTheCountGoesOnAfterIt(source: Source, phase: FlayerPhase) throws {
        let viewer = try Viewer(source)
        defer { viewer.close() }
        viewer.become(.loading)
        viewer.engineBegins()
        #expect(viewer.line(at: 10) == waited(10))
        viewer.become(phase)
        viewer.reading = .speed
        for second in 11...15 { #expect(viewer.line(at: Double(second))?.kind == .speed, "\(second)") }
        viewer.reading = .silence
        for second in 16...18 { #expect(viewer.line(at: Double(second))?.kind == .speed, "\(second)") }
        #expect(viewer.line(at: 19) == silence(4) && viewer.line(at: 25) == silence(10))
        // What goes through the cache is always known.
        guard source != .cache else { return }
        viewer.reading = .nothing
        #expect(viewer.line(at: 26) == nil && viewer.line(at: 28) == nil && viewer.line(at: 29) == waited(29) && viewer.line(at: 30) == waited(30))
        viewer.reading = .speed
        #expect(viewer.line(at: 31)?.kind == .speed)
    }

    @Test(arguments: Source.allCases) func aBufferingIsCountedFromItsOwnBeginning(source: Source) throws {
        let viewer = try Viewer(source)
        defer { viewer.close() }
        viewer.become(.loading)
        viewer.engineBegins()
        #expect(viewer.line(at: 30) == waited(30))
        viewer.showPicture()
        viewer.become(.playing)
        #expect(viewer.line(at: 35) == nil)
        viewer.pass(to: 40)
        viewer.become(Self.buffering)
        #expect(viewer.line(at: 43) == nil && viewer.line(at: 45) == waited(5))
        viewer.become(.buffering(progress: 0.5))
        #expect(viewer.line(at: 50) == waited(10))
        viewer.become(.playing)
        viewer.pass(to: 60)
        viewer.become(Self.buffering)
        #expect(viewer.line(at: 63) == nil && viewer.line(at: 64) == waited(4))
        guard source != .system else { return }
        viewer.reading = .speed
        #expect(viewer.line(at: 65)?.kind == .speed)
        viewer.reading = .silence
        #expect(viewer.line(at: 68)?.kind == .speed && viewer.line(at: 69) == silence(4))
        // What goes through the cache is always known.
        guard source != .cache else { return }
        viewer.reading = .nothing
        #expect(viewer.line(at: 70) == nil && viewer.line(at: 72) == nil && viewer.line(at: 73) == waited(13))
    }

    /// The engine calls it playing, the card stays for want of a picture, and the meter does not listen for silence then.
    @Test func aBroadcastWithoutAPictureWhoseDataStops() throws {
        let viewer = try Viewer(.broadcast)
        defer { viewer.close() }
        viewer.become(.opening(.resolvingRoom))
        #expect(viewer.line(at: 5) == waited(5))
        viewer.become(.loading)
        viewer.engineBegins()
        viewer.reading = .speed
        #expect(viewer.line(at: 8)?.kind == .speed)
        viewer.become(.playing)
        #expect(viewer.line(at: 10)?.kind == .speed)
        viewer.reading = .silence
        #expect(viewer.line(at: 14)?.kind == .speed && viewer.line(at: 15) == nil && viewer.line(at: 17) == nil)
        for second in 18...90 { #expect(viewer.line(at: Double(second)) == waited(Double(second)), "\(second)") }
    }

    /// The meter goes on with the old stream during the change. The count begins with the choice, also with a second one, and goes on when the new stream has
    /// its place.
    @Test(arguments: [Source.cache, .direct, .system]) func anotherClarityIsCountedFromTheChoice(source: Source) throws {
        let viewer = try Viewer(source)
        defer { viewer.close() }
        viewer.showPicture()
        viewer.become(Self.buffering)
        viewer.engineBegins()
        viewer.reading = .speed
        #expect(source == .system ? viewer.line(at: 10) == waited(10) : viewer.line(at: 10)?.kind == .speed)
        viewer.become(Self.buffering, switching: true)
        #expect(viewer.line(at: 13) == nil && viewer.line(at: 14) == waited(4))
        viewer.become(.loading)
        #expect(viewer.line(at: 20) == waited(10))
        // The system engine loads the new stream paused, of its own accord.
        viewer.become(.paused)
        viewer.pass(to: 26)
        viewer.become(.loading)
        #expect(viewer.line(at: 27) == waited(17))
        viewer.session.noteStreamChoice()
        #expect(viewer.line(at: 30) == nil && viewer.line(at: 31) == waited(4))
        viewer.engineHasAnotherStream()
        viewer.become(Self.buffering, switching: false)
        #expect(viewer.line(at: 37) == waited(10))
        viewer.reading = .speed
        if source != .system { #expect(viewer.line(at: 38)?.kind == .speed) }
    }

    /// The cache counts the old stream anew each second, and each of these numbers would be news.
    @Test func theCacheSaysNothingOfTheOldClarity() throws {
        let viewer = try Viewer(.cache)
        defer { viewer.close() }
        viewer.showPicture()
        viewer.become(Self.buffering)
        viewer.engineBegins()
        viewer.reading = .speed
        #expect(viewer.line(at: 5)?.kind == .speed && viewer.status.usesRemoteCache && viewer.status.readBeatIsRunning)
        viewer.become(Self.buffering, switching: true)
        for second in 6...20 {
            if second == 12 { viewer.reading = .silence }
            #expect(viewer.line(at: Double(second)) == (second > 8 ? waited(Double(second - 5)) : nil), "\(second)")
        }
        #expect(viewer.status.secondsWithoutData() ?? 0 > PlayerBufferWord.patience, "the old stream has been silent, and nobody says so")
        viewer.engineHasAnotherStream()
        viewer.become(Self.buffering, switching: false)
        #expect(viewer.line(at: 21) == waited(16))
        viewer.reading = .speed
        #expect(viewer.line(at: 22)?.kind == .speed)
    }

    /// The film stands still and another clarity is chosen: nothing is waited for before the card comes, and that wait is no pause.
    @Test(arguments: [Source.cache, .direct, .system]) func anotherClarityForAFilmThatIsPausedIsWaitedFor(source: Source) throws {
        let viewer = try Viewer(source)
        defer { viewer.close() }
        viewer.showPicture()
        viewer.become(.playing)
        viewer.engineBegins()
        viewer.pass(to: 10)
        viewer.become(.paused, plays: false)
        viewer.pass(to: 30)
        viewer.become(.paused, switching: true)
        viewer.pass(to: 35)
        viewer.become(.loading)
        #expect(viewer.line(at: 38) == nil && viewer.line(at: 40) == waited(5))
    }

    /// A broadcast that had a picture. Until the new line loads the old one is waited for, and the count begins anew once, not twice.
    @Test func anotherLineIsCountedAnew() throws {
        let viewer = try Viewer(.broadcast)
        defer { viewer.close() }
        viewer.showPicture()
        viewer.become(Self.buffering)
        viewer.engineBegins()
        #expect(viewer.line(at: 10) == waited(10))
        viewer.session.noteStreamChoice()
        #expect(viewer.line(at: 15) == waited(15))
        viewer.become(.loading)
        #expect(viewer.line(at: 18) == nil && viewer.line(at: 19) == waited(4))
        viewer.reading = .speed
        #expect(viewer.line(at: 20)?.kind == .speed)
        viewer.reading = .nothing
        #expect(viewer.line(at: 21) == nil && viewer.line(at: 24) == waited(9))
        viewer.reading = .speed
        #expect(viewer.line(at: 25)?.kind == .speed)
        viewer.reading = .silence
        #expect(viewer.line(at: 28)?.kind == .speed && viewer.line(at: 29) == silence(4))
    }

    /// One line still loads when another is chosen, and the player goes on saying 正在载入…: neither the speed of the first nor its wait is that of the second.
    @Test(arguments: [true, false]) func anotherLineWhileTheLastOneLoads(hadPicture: Bool) throws {
        let viewer = try Viewer(.broadcast)
        defer { viewer.close() }
        if hadPicture { viewer.showPicture() }
        viewer.become(hadPicture ? Self.buffering : .opening(.resolvingRoom))
        #expect(viewer.line(at: 5) == waited(5))
        viewer.become(.loading)
        viewer.engineBegins()
        #expect(viewer.line(at: 10) == waited(hadPicture ? 5 : 10), "the first load is a step of the opening")
        viewer.reading = .speed
        #expect(viewer.line(at: 12)?.kind == .speed)
        viewer.session.noteStreamChoice()
        // The engine's last numbers still stand there for a moment.
        viewer.reading = .silence
        #expect(viewer.line(at: 13) == nil)
        viewer.reading = .nothing
        #expect(viewer.line(at: 15) == nil && viewer.line(at: 16) == waited(4))
        viewer.reading = .speed
        #expect(viewer.line(at: 17)?.kind == .speed)
        viewer.reading = .silence
        #expect(viewer.line(at: 20)?.kind == .speed && viewer.line(at: 21) == silence(4))
    }

    /// Chosen before the engine has begun with the first line: then the load is that of another one.
    @Test func anotherLineBeforeTheFirstLoads() throws {
        let viewer = try Viewer(.broadcast)
        defer { viewer.close() }
        viewer.become(.opening(.selectingVariant))
        viewer.pass(to: 5)
        viewer.session.noteStreamChoice()
        #expect(viewer.line(at: 8) == waited(8))
        viewer.become(.loading)
        #expect(viewer.line(at: 11) == nil && viewer.line(at: 12) == waited(4))
    }

    @Test(arguments: Source.allCases) func aPauseIsNotCounted(source: Source) throws {
        let viewer = try Viewer(source)
        defer { viewer.close() }
        viewer.become(.loading)
        viewer.engineBegins()
        #expect(viewer.line(at: 10) == waited(10))
        // 正在载入… stands there in the pause as well, and so does the number.
        viewer.become(.loading, plays: false)
        #expect(viewer.line(at: 11) == waited(10) && viewer.line(at: 60) == waited(10))
        viewer.become(.loading, plays: true)
        #expect(viewer.line(at: 61) == waited(11) && viewer.line(at: 65) == waited(15))
        viewer.showPicture()
        viewer.become(.playing)
        viewer.pass(to: 70)
        viewer.become(Self.buffering)
        #expect(viewer.line(at: 80) == waited(10))
        viewer.become(.paused, plays: false)
        viewer.pass(to: 200)
        viewer.become(Self.buffering, plays: true)
        #expect(viewer.line(at: 201) == waited(11))
        // Paused before the first word: there is none until the wait itself has been long enough.
        viewer.become(.playing)
        viewer.pass(to: 300)
        viewer.become(Self.buffering)
        viewer.line(at: 302)
        viewer.become(Self.buffering, plays: false)
        #expect(viewer.line(at: 350) == nil)
        viewer.become(Self.buffering, plays: true)
        #expect(viewer.line(at: 351) == nil && viewer.line(at: 352) == waited(4))
    }

    /// The meter of a film knows nothing in a pause. The last speed stays for as long as it always does, and then the time stands there that had been waited before.
    @Test(arguments: [Source.cache, .direct]) func theLastSpeedStaysForAMomentInAPause(source: Source) throws {
        let viewer = try Viewer(source)
        defer { viewer.close() }
        viewer.become(.loading)
        viewer.engineBegins()
        viewer.reading = .speed
        #expect(viewer.line(at: 10)?.kind == .speed)
        viewer.become(.loading, plays: false)
        for second in 11...20 {
            let word = viewer.line(at: Double(second))
            #expect(second <= 14 ? word?.kind == .speed : word == (second <= 17 ? nil : waited(10)), "\(second)")
            #expect(viewer.status.readBytesPerSecond == nil)
        }
        #expect(viewer.line(at: 60) == waited(10))
        viewer.become(.loading, plays: true)
        #expect(viewer.line(at: 62)?.kind == .speed)
    }

    /// A broadcast goes on loading in a pause, also when it was opened to stand still, and its meter goes on with it.
    @Test(arguments: [true, false]) func aBroadcastThatLoadsIsReadInAPause(openedToPlay: Bool) throws {
        let viewer = try Viewer(.broadcast)
        defer { viewer.close() }
        viewer.open(toPlay: openedToPlay)
        viewer.become(.loading)
        viewer.engineBegins()
        viewer.reading = .speed
        #expect(viewer.line(at: 10)?.kind == .speed)
        viewer.become(.loading, plays: false)
        for second in 11...20 { #expect(viewer.line(at: Double(second))?.kind == .speed && viewer.status.readBytesPerSecond != nil, "\(second)") }
        viewer.reading = .silence
        #expect(viewer.line(at: 23)?.kind == .speed && viewer.line(at: 24) == silence(4) && viewer.line(at: 60) == silence(40))
    }

    /// 打开后自动开始播放 is off: the viewer waits for the first picture all the same. Only what was to play can be paused.
    @Test(arguments: Source.allCases) func aFilmOpenedToStandStillIsWaitedFor(source: Source) throws {
        let viewer = try Viewer(source)
        defer { viewer.close() }
        viewer.open(toPlay: false)
        viewer.become(.loading)
        viewer.engineBegins()
        #expect(viewer.line(at: 10) == waited(10))
        viewer.become(.loading, plays: true)
        #expect(viewer.line(at: 20) == waited(20))
        viewer.become(.loading, plays: false)
        #expect(viewer.line(at: 40) == waited(20))
        viewer.open(toPlay: false)
        viewer.become(.loading)
        #expect(viewer.line(at: 45) == waited(5))
        // The engine has it and stands still, with the button to play in the middle.
        viewer.become(.paused)
        viewer.pass(to: 100)
        viewer.become(.playing, plays: true)
        #expect(viewer.line(at: 101) == waited(6))
    }

    @Test(arguments: ["failed", "ended", "closed", "another film", "reconnecting"]) func aWaitIsOver(how: String) throws {
        let viewer = try Viewer(how == "reconnecting" ? .broadcast : .direct), session = viewer.session
        defer { viewer.close() }
        viewer.become(.loading)
        #expect(viewer.line(at: 20) == waited(20))
        switch how {
        case "failed": viewer.become(.failed(FlayerError(category: .timeout, message: "fixture")))
        case "ended": viewer.become(.ended)
        case "closed": session.controller.close(); PlayerStreamObserver.tell(session)
        case "reconnecting": session.model.live?.isReconnecting = true; viewer.become(.loading)
        default: break
        }
        viewer.pass(to: 30)
        if how == "closed" || how == "another film" { viewer.open() }
        session.model.live?.isReconnecting = false
        viewer.become(.loading)
        #expect(viewer.line(at: 33) == nil && viewer.line(at: 35) == waited(5))
    }

    /// The system engine may fail and leave the film to mpv within one opening, and a clarity that fails gives the old one its place back. The viewer waits on.
    @Test func anEngineThatGivesUpOnTheWayDoesNotEndTheWait() throws {
        let viewer = try Viewer(.system), failed = FlayerPhase.failed(FlayerError(category: .decoderFailure, message: "fixture"))
        defer { viewer.close() }
        viewer.become(.loading, stage: .loading)
        #expect(viewer.line(at: 18) == waited(18))
        viewer.become(failed)
        viewer.pass(to: 22)
        viewer.become(.loading)
        #expect(viewer.line(at: 23) == waited(23))
        viewer.become(failed, stage: .failed)
        viewer.pass(to: 30)
        viewer.become(.loading, stage: .loading)
        #expect(viewer.line(at: 33) == nil && viewer.line(at: 34) == waited(4), "it had really failed")
        viewer.showPicture()
        viewer.become(.playing, stage: .ready)
        viewer.pass(to: 40)
        viewer.become(.loading, switching: true)
        #expect(viewer.line(at: 50) == waited(10))
        for phase in [failed, .idle] {
            viewer.become(phase)
            viewer.pass(to: 52)
            viewer.become(.loading)
        }
        #expect(viewer.line(at: 53) == waited(13))
        viewer.become(failed, switching: false)
        viewer.pass(to: 60)
        viewer.become(Self.buffering)
        #expect(viewer.line(at: 63) == nil && viewer.line(at: 64) == waited(4))
    }

    /// An engine that is opened after another has given up brings a meter of its own: what it reads is said, and the wait is still that of the viewer. The cache
    /// makes way for the address itself, an old address for a fresh one, the system engine for mpv.
    @Test(arguments: [(Source.cache, Source.direct), (.direct, .direct), (.system, .direct), (.system, .cache)])
    func whatGoesOnAfterAnEngineGaveUpIsRead(first: Source, second: Source) throws {
        let viewer = try Viewer(first)
        defer { viewer.close() }
        viewer.become(.loading, stage: .loading)
        viewer.engineBegins()
        viewer.reading = first == .system ? .nothing : .speed
        #expect(viewer.line(at: 10)?.kind == (first == .system ? .waited : .speed))
        viewer.engineGivesUp(for: second)
        // The last speed stays for as long as it always does.
        #expect(viewer.line(at: 14)?.kind == (first == .system ? .waited : .speed) && viewer.line(at: 18) == waited(18))
        viewer.engineBegins()
        viewer.become(.loading)
        #expect(viewer.line(at: 20) == waited(20))
        viewer.reading = .speed
        #expect(viewer.line(at: 21)?.kind == .speed)
        viewer.reading = .silence
        #expect(viewer.line(at: 24)?.kind == .speed && viewer.line(at: 25) == silence(4) && viewer.line(at: 40) == silence(19))
    }

    /// The picture that was waited for came while the film stood still. Going on much later is not that wait, although the engine may say at once that it runs dry.
    @Test(arguments: Source.allCases, [true, false]) func aWaitIsOverWhenItsPictureStandsStill(source: Source, toPlay: Bool) throws {
        let viewer = try Viewer(source)
        defer { viewer.close() }
        viewer.open(toPlay: toPlay)
        viewer.become(.loading, stage: .loading)
        viewer.engineBegins()
        viewer.become(Self.buffering)
        #expect(viewer.line(at: 12) == waited(12))
        viewer.become(.paused, plays: false, stage: .ready)
        viewer.showPicture()
        viewer.pass(to: 300)
        viewer.become(Self.buffering, plays: true)
        #expect(viewer.line(at: 303) == nil && viewer.line(at: 304) == waited(4))
        // Another clarity or line, chosen in the pause.
        viewer.become(.playing)
        viewer.become(.paused, plays: false)
        viewer.pass(to: 310)
        viewer.become(.loading, switching: source != .broadcast)
        viewer.become(Self.buffering)
        #expect(viewer.line(at: 320) == waited(10))
        viewer.become(.paused, switching: false)
        viewer.pass(to: 400)
        viewer.become(Self.buffering, plays: true)
        #expect(viewer.line(at: 403) == nil && viewer.line(at: 404) == waited(4))
    }

    /// The system engine calls itself paused at once when the viewer pauses while another clarity loads. The picture that is there is of the old one.
    @Test(arguments: [true, false]) func aPauseWhileAnotherClarityLoadsIsNotCounted(played: Bool) throws {
        let viewer = try Viewer(.system)
        defer { viewer.close() }
        viewer.showPicture()
        viewer.become(played ? .playing : .paused, plays: played)
        viewer.become(.loading, switching: true)
        #expect(viewer.line(at: 10) == waited(10))
        viewer.become(.paused, plays: false)
        viewer.pass(to: 100)
        viewer.become(.loading, plays: true)
        #expect(viewer.line(at: 101) == waited(11))
        // It is over with the change, also when the new clarity stands still.
        viewer.become(.paused, plays: false)
        viewer.become(.paused, switching: false)
        viewer.pass(to: 200)
        viewer.become(Self.buffering, plays: true)
        #expect(viewer.line(at: 203) == nil && viewer.line(at: 204) == waited(4))
    }

    /// The film has run dry when another clarity is chosen. mpv cannot be paused before it has that one, and until then the player goes on calling it a
    /// buffering: the card stays there in the pause, and so does the number.
    @Test(arguments: [Source.cache, .direct]) func theCountStandsStillInAPauseWhileMPVLoadsAnotherClarity(source: Source) throws {
        let viewer = try Viewer(source)
        defer { viewer.close() }
        viewer.showPicture()
        viewer.become(Self.buffering)
        viewer.engineBegins()
        #expect(viewer.line(at: 5) == waited(5))
        viewer.become(Self.buffering, switching: true)
        #expect(viewer.line(at: 15) == waited(10))
        viewer.become(Self.buffering, plays: false)
        #expect(viewer.line(at: 16) == waited(10) && viewer.line(at: 60) == waited(10))
        viewer.become(Self.buffering, plays: true)
        #expect(viewer.line(at: 61) == waited(11))
    }

    /// What the viewer picks: the clarity of a web video, the clarity or the line of a broadcast.
    enum Choice: CaseIterable, Sendable { case clarity, variant, line }

    /// Through the player itself, while a stream still loads. What it turns down leaves that one loading. For one it takes it first asks for a fresh address,
    /// and nothing it shows is different from before.
    @Test(arguments: Choice.allCases) func onlyAChoiceThatIsTakenBeginsTheCountAnew(of choice: Choice) async throws {
        let live = choice != .clarity
        let viewer = try Viewer(live ? .broadcast : .direct), session = viewer.session, controller = session.controller
        let (events, entered) = AsyncStream<Void>.makeStream(), (held, release) = AsyncStream<Void>.makeStream()
        defer { controller.close(); release.finish(); viewer.close() }
        func choose(_ id: String) {
            switch choice {
            case .clarity: session.selectWebQuality(id)
            case .variant: session.selectLiveVariant(id)
            case .line: session.selectLiveLine(id)
            }
        }
        viewer.showPicture()
        viewer.become(.loading, switching: !live)
        #expect(viewer.line(at: 10) == waited(10))
        choose("720p")
        for _ in 0..<50 { await Task.yield() }
        #expect(session.ui.osd != nil && viewer.line(at: 11) == waited(11), "the player has no such stream")

        let page = URL(string: "https://fixture.invalid/watch/1")!
        let streams = [360, 720].map { (height: Int) in
            LiveStreamCandidate(id: "\(height)", variantID: choice == .line ? "v" : "\(height)p", label: "\(height)p", url: URL(string: "https://cdn.invalid/\(height).m3u8")!,
                                codec: "avc", transport: .hls, lineID: choice == .variant ? "l" : "\(height)p", expiresAt: .distantPast, height: height)
        }
        let adapter = QualityFixtureAdapter(host: "fixture.invalid", status: live ? .live : .replay) { streams }
        adapter.willFetch = { entered.yield(()); for await _ in held {} }
        controller.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [adapter]), session: controller.liveHTTPSession)
        let room = LiveRoomInfo(platform: adapter.platform, roomID: "1", pageURL: page, title: "fixture", status: adapter.status)
        let resolution = LiveRoomResolution(room: room, candidates: streams, selected: streams[0], warnings: [], resolvedAt: Date(),
                                            timing: .init(roomSeconds: 0, streamSeconds: 0, probeSeconds: 0))
        controller.installLiveRecoveryFixtureForTesting(core: try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .software)), original: MediaSource(url: page),
                                                        resolution: resolution, retryBudget: .init(), deadline: .distantFuture)
        if !live { controller.webQuality.publish(resolution, choice: .automatic, playing: streams[0], options: .init()) }
        choose("720p")
        // It ends by itself when the player never asks.
        let limit = Task { try await Task.sleep(for: .seconds(20)); entered.finish() }
        defer { limit.cancel() }
        var iterator = events.makeAsyncIterator()
        try #require(await iterator.next() != nil, "\(String(describing: session.ui.osd))")
        #expect(viewer.line(at: 14) == nil && viewer.line(at: 15) == waited(4))
    }

    /// The clarity that plays, picked again before another one has begun to load: the player sees at once that there is nothing to do. Later it would load it
    /// again, which counts. A second of silence stands for the video, so the player really has it open.
    @Test func theClarityThatPlaysAlreadyIsNoChoice() async throws {
        let viewer = try Viewer(.direct), session = viewer.session, controller = session.controller, quality = controller.webQuality
        defer { controller.close(); viewer.close() }
        let sound = viewer.fixture.folder.appendingPathComponent("a.wav")
        func number(_ value: Int, bytes: Int) -> Data { Data((0..<bytes).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }) }
        let format = number(1, bytes: 2) + number(1, bytes: 2) + number(8_000, bytes: 4) + number(16_000, bytes: 4) + number(2, bytes: 2) + number(16, bytes: 2)
        try (Data("RIFF".utf8) + number(16_036, bytes: 4) + Data("WAVEfmt ".utf8) + number(16, bytes: 4) + format + Data("data".utf8) + number(16_000, bytes: 4)
            + Data(count: 16_000)).write(to: sound)
        let adapter = QualityFixtureAdapter(host: "fixture.invalid") {
            [360, 720].map { (height: Int) in
                LiveStreamCandidate(id: "\(height)", variantID: "\(height)", label: "\(height)p", url: sound, codec: "avc", transport: .http, lineID: "l", height: height)
            }
        }
        controller.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [adapter]), session: controller.liveHTTPSession)
        try await controller.open(.init(source: .url(URL(string: "https://fixture.invalid/watch/1")!), autoplay: false, enginePreference: .mpv))
        let playing = quality.playingEntryID
        #expect(playing != nil)
        viewer.showPicture()
        viewer.become(Self.buffering, plays: true, switching: true)
        #expect(viewer.line(at: 10) == waited(10))
        session.selectWebQuality(playing ?? "")
        for _ in 0..<50 { await Task.yield() }
        #expect(!quality.isSwitching && session.ui.osd == nil, "the player has been asked, and has nothing to say to it")
        viewer.become(Self.buffering, plays: true)
        #expect(viewer.line(at: 11) == waited(11))
        await controller.shutdown()
    }

    /// The meter counts anew from a jump on the time line. Where there is no meter the viewer goes on waiting.
    @Test func aSeekDoesNotEndTheWait() throws {
        let unknown = try Viewer(.system)
        defer { unknown.close() }
        unknown.showPicture()
        unknown.become(Self.buffering)
        #expect(unknown.line(at: 10) == waited(10))
        unknown.status.noteSeek()
        #expect(unknown.line(at: 11) == waited(11))
        let known = try Viewer(.direct)
        defer { known.close() }
        known.showPicture()
        known.become(Self.buffering)
        known.engineBegins()
        known.reading = .speed
        known.line(at: 2)
        known.reading = .silence
        #expect(known.line(at: 40) == silence(38))
        known.status.noteSeek()
        #expect(known.line(at: 41) == nil && known.line(at: 43) == nil && known.line(at: 44) == silence(4))
        known.status.noteSeek()
        known.reading = .nothing
        #expect(known.line(at: 47) == nil && known.line(at: 48) == waited(48))
    }

    /// The next wait does not begin with the time since the first. A list may hide the line all the while: then only the player itself can tell that the film
    /// has played in between.
    @Test(arguments: [false, true]) func theNextWaitIsNotCountedFromTheLast(behindAList: Bool) async throws {
        let fixture = try PlayerChromeFixture(), session = fixture.session
        var now: TimeInterval = 1_000
        session.ui.bufferMemory.clock = { now }
        defer { session.ui.bufferMemory.clock = { 0 }; withExtendedLifetime(fixture) {} }
        session.controller.adoptOpenedItemForTesting(MediaSource(url: URL(fileURLWithPath: "/fixture/a.mkv")))
        session.model.media = .init(title: "fixture", isAudioOnly: false, width: 1920, height: 1080, engine: .mpv, renderer: "fixture")
        session.controller.webQuality.playsAfterSwitch = true
        session.controller.firstFrame.mark(session.controller.generation)
        session.model.phase = Self.buffering
        session.ui.inspectorTab = .info
        session.ui.inspectorVisible = behindAList
        let stage = await RoomPageStage(PlayerChromeView(session: session), size: behindAList ? CGSize(width: 640, height: 400) : CGSize(width: 1180, height: 700))
        defer { stage.close() }
        #expect((stage.frames["player.center.title"] == nil) == behindAList && (stage.frames["player.inspector"] != nil) == behindAList)
        now += 40
        session.model.phase = .playing
        await stage.settle()
        now += 100
        session.model.phase = Self.buffering
        await stage.settle()
        #expect(PlayerBufferNote.word(in: session) == nil)
        now += 5
        #expect(PlayerBufferNote.word(in: session) == waited(5))
    }

    /// In a narrow window an open list has the picture to itself. The wait may begin behind it, also with another film that was chosen in it, and is told at
    /// once when the list closes.
    @Test(arguments: [false, true]) func theCountGoesOnBehindAList(anotherFilm: Bool) async throws {
        let fixture = try PlayerChromeFixture(), session = fixture.session
        var now: TimeInterval = 1_000
        session.ui.bufferMemory.clock = { now }
        defer { session.ui.bufferMemory.clock = { 0 }; withExtendedLifetime(fixture) {} }
        func open() {
            session.controller.adoptOpenedItemForTesting(MediaSource(url: URL(fileURLWithPath: "/fixture/a.mkv")))
            session.model.media = .init(title: "fixture", isAudioOnly: false, width: 1920, height: 1080, engine: .mpv, renderer: "fixture")
            session.controller.webQuality.playsAfterSwitch = true
        }
        open()
        session.model.phase = .loading
        if !anotherFilm {
            session.controller.firstFrame.mark(session.controller.generation)
            session.model.phase = Self.buffering
        }
        session.ui.inspectorTab = .info
        session.ui.inspectorVisible = true
        let stage = await RoomPageStage(PlayerChromeView(session: session), size: CGSize(width: 640, height: 400))
        defer { stage.close() }
        now += 40
        if anotherFilm {
            session.controller.close()
            open()
            session.model.phase = .loading
            await stage.settle()
            now += 20
        }
        #expect(stage.frames["player.center.title"] == nil && stage.frames["player.inspector"] != nil, "nothing of it has been on the screen")
        session.ui.inspectorVisible = false
        #expect(await stage.until { stage.frames["player.center.buffer"] != nil })
        #expect(PlayerBufferNote.word(in: session) == waited(anotherFilm ? 20 : 40))
    }

    // MARK: Another stream of the same film

    /// A web video that comes without Flayer's cache: what is read of it, and by which clock.
    @MainActor private final class Direct {
        let session: FlayerSession
        /// Added to the clock of the Mac, by which the line itself goes.
        var later: TimeInterval { get { ahead.now } set { ahead.now = newValue } }
        private let ahead = Clock(0)
        var status: PlaybackBufferState { session.bufferStatus }

        init(_ session: FlayerSession) {
            self.session = session
            session.controller.adoptOpenedItemForTesting(MediaSource(url: URL(string: "https://fixture.invalid/a.m3u8")!))
            session.model.media = .init(title: "fixture", isAudioOnly: false, width: 1920, height: 1080, engine: .mpv, renderer: "fixture")
            status.useClock { [ahead] in ProcessInfo.processInfo.systemUptime + ahead.now }
            status.readBeatSleep = { try await Task.sleep(for: .seconds(600)) }
            status.begin(generation: session.controller.generation, fileSizeBytes: nil, durationSeconds: nil, usesRemoteCache: false, isPersistentCache: false)
            status.configureReadMeter(enabled: true, fetcher: nil)
        }

        func close() { status.reset(); status.useClock { ProcessInfo.processInfo.systemUptime } }

        /// `forward`: what the engine holds ahead, nil while it has nothing of the stream.
        func read(_ forward: Int64?, speed: Double?) {
            status.updateMPV(generation: session.controller.generation, forwardBytes: forward, cacheSeconds: nil, rawInputBytesPerSecond: speed, cacheSpeedBytesPerSecond: nil,
                             fileSizeBytes: nil, durationSeconds: nil, videoBitrate: nil, audioBitrate: nil, isBuffering: true, cacheEOF: false)
        }
    }

    /// Something that was read stands on the line. On a very slow Mac the time of the wait itself may stand there, which is not read of any stream.
    private func isRead(_ stage: RoomPageStage, _ session: FlayerSession) -> Bool {
        stage.frames["player.center.buffer"] != nil && PlayerBufferNote.word(in: session)?.kind != .waited
    }

    /// Another clarity is chosen while the film waits. The engine loads the new stream, but the meter hears nothing of it before it is ready and goes on with
    /// the old one: neither the wait nor the speed of that one is said, during the change or after it, until something of the new one is known.
    @Test(arguments: [true, false]) func whatWasReadOfTheOldStreamIsNotSaidOfTheNewClarity(waited: Bool) async throws {
        let fixture = try PlayerChromeFixture(), session = fixture.session, direct = Direct(session), quality = session.controller.webQuality
        defer { quality.isSwitching = false; direct.close(); withExtendedLifetime(fixture) {} }
        // The time that the windows of this test take is no wait of the film: what was read of a stream stays until something ends it.
        session.ui.bufferMemory.clock = { 0 }
        session.model.phase = .buffering(progress: nil)
        direct.read(9_000, speed: 2_000_000)
        if waited { direct.later = 47; direct.read(9_000, speed: 2_000_000) }
        func stage() async throws -> (said: Bool, title: CGRect) {
            let stage = await RoomPageStage(CenterIndicatorView(session: session), size: CGSize(width: 1180, height: 700))
            defer { stage.close() }
            return (isRead(stage, session), try #require(stage.frames["player.center.title"]))
        }
        let before = try await stage()
        #expect(before.said && (direct.status.secondsWithoutData() ?? 0 >= 47) == waited)
        quality.isSwitching = true
        let during = try await stage()
        #expect(!during.said && during.title == before.title, "\(before) \(during)")
        quality.isSwitching = false
        let after = try await stage()
        #expect(!after.said && after.title == before.title, "nothing of the new stream has been read: \(after)")
        direct.read(12_000, speed: 1_000_000)
        let new = try await stage()
        #expect(new.said && new.title == before.title, "\(new)")
    }

    /// The new stream has been waited for no longer than it has its place, also when nothing of it ever comes.
    @Test func theWaitForTheNewStreamBeginsWhenItHasItsPlace() {
        let clock = Clock(100), status = PlaybackBufferState(clock: { clock.now }), memory = PlayerBufferMemory()
        defer { status.reset() }
        status.readBeatSleep = { try await Task.sleep(for: .seconds(600)) }
        status.begin(generation: 7, fileSizeBytes: nil, durationSeconds: nil, usesRemoteCache: false, isPersistentCache: false)
        status.configureReadMeter(enabled: true, fetcher: nil)
        var held: (forward: Int64, speed: Double) = (9_000, 2_000_000)
        /// What the line says once the engine has been read at that time.
        func said(at now: TimeInterval, _ change: PlayerStreamChange? = nil) -> PlayerBufferWord? {
            clock.now = now
            status.updateMPV(generation: 7, forwardBytes: held.forward, cacheSeconds: nil, rawInputBytesPerSecond: held.speed, cacheSpeedBytesPerSecond: nil,
                             fileSizeBytes: nil, durationSeconds: nil, videoBitrate: nil, audioBitrate: nil, isBuffering: true, cacheEOF: false)
            return memory.word(of: status, change: change, item: 7, now: now)
        }
        func wait(_ seconds: TimeInterval) -> PlayerBufferWord? { .of(bytesPerSecond: nil, quiet: seconds) }
        func speed(_ bytes: Double) -> PlayerBufferWord? { .of(bytesPerSecond: bytes, quiet: nil) }
        #expect(said(at: 100) == speed(2_000_000) && said(at: 147) == wait(47))
        for now in 148...160 { #expect(said(at: TimeInterval(now), .unheard) == nil, "\(now)") }
        #expect(said(at: 161) == nil && said(at: 164) == nil && said(at: 166) == wait(5))
        held = (12_000, 1_000_000)
        #expect(said(at: 167) == speed(1_000_000) && said(at: 177) == wait(10))
        // A broadcast: the wait and the speed are over with the first word of the change, and what is read from then on is said.
        held = (13_000, 3_000_000)
        #expect(said(at: 200) == speed(3_000_000) && said(at: 200.1, .heard) == nil && said(at: 210, .heard) == wait(9))
        held = (14_000, 4_000_000)
        #expect(said(at: 211, .heard) == speed(4_000_000) && said(at: 212) == speed(4_000_000))
    }

    /// The same change while the film plays: the line is not there, so the player has to tell of it.
    @Test func aChangeOfClarityWhileTheFilmPlaysEndsTheOldSpeedToo() async throws {
        let fixture = try PlayerChromeFixture(), session = fixture.session, direct = Direct(session), quality = session.controller.webQuality
        defer { quality.isSwitching = false; direct.close(); withExtendedLifetime(fixture) {} }
        for changes in [false, true] {
            // The speed was said in a wait before this. With its first picture shown the film plays with nothing in the middle.
            session.model.phase = .playing
            session.controller.firstFrame.mark(session.controller.generation)
            direct.later += 100
            direct.read(9_000 + Int64(direct.later), speed: 2_000_000 + direct.later)
            let read = ProcessInfo.processInfo.systemUptime
            #expect(session.ui.bufferMemory.word(of: direct.status, change: nil, item: session.controller.generation) != nil)
            let stage = await RoomPageStage(PlayerChromeView(session: session), size: CGSize(width: 1180, height: 700))
            defer { stage.close() }
            #expect(stage.frames["player.center.title"] == nil)
            quality.isSwitching = changes
            await stage.settle()
            quality.isSwitching = false
            await stage.settle()
            direct.read(nil, speed: nil)
            session.model.phase = .buffering(progress: nil)
            #expect(await stage.until { stage.frames["player.center.title"] != nil })
            let said = isRead(stage, session)
            #expect(!changes || !said, "not the speed of another stream")
            // A busy Mac may have taken longer than the last speed stays.
            if !changes, ProcessInfo.processInfo.systemUptime - read < PlayerBufferWord.patience { #expect(said, "the last speed of the same stream stays for a moment") }
        }
    }

    /// Another line of a broadcast: the meter begins anew by itself as soon as the engine loads it. Only the last speed was left standing.
    @Test func theSpeedOfTheOldLineIsNotSaidOfTheNew() async throws {
        let fixture = try PlayerChromeFixture(), session = fixture.session, direct = Direct(session)
        defer { direct.close(); withExtendedLifetime(fixture) {} }
        session.model.live = FlayerLiveState(platform: .init(id: "fixture", displayName: "Fixture", brandColorHex: 0), roomID: "room", roomTitle: "fixture")
        session.model.phase = .buffering(progress: nil)
        direct.read(9_000, speed: 2_000_000)
        let stage = await RoomPageStage(CenterIndicatorView(session: session), size: CGSize(width: 1180, height: 700))
        defer { stage.close() }
        #expect(stage.frames["player.center.buffer"] != nil)
        stage.forget()
        direct.read(nil, speed: nil)
        session.model.phase = .loading
        #expect(await stage.until { stage.frames["player.center.title"] != nil })
        #expect(!isRead(stage, session), "nothing has been read of it")
        direct.read(500, speed: 700_000)
        #expect(await stage.until { isRead(stage, session) }, "what is read of it is said while it loads")
    }

    /// One memory goes through the whole time of the player, so the next film must not begin with the speed of the last.
    @Test func theNextFilmBeginsWithoutTheOldSpeed() {
        let memory = PlayerBufferMemory()
        #expect(memory.word(bytesPerSecond: 2_000_000, quiet: nil, item: 1, now: 10) != nil)
        #expect(memory.word(bytesPerSecond: nil, quiet: nil, item: 1, now: 11) != nil)
        #expect(memory.word(bytesPerSecond: nil, quiet: nil, item: 2, now: 11.5) == nil)
        #expect(memory.word(bytesPerSecond: nil, quiet: nil, item: 1, now: 12) == nil)
    }

    /// While a film opens, in every step of it: the word stands, the speed or the wait below it, and 取消. Nothing moves when the line comes.
    @Test func aFilmThatOpensSaysHowFastTheDataComes() async throws {
        let fixture = try PlayerChromeFixture(), session = fixture.session
        defer { withExtendedLifetime(fixture) {} }
        session.controller.adoptOpenedItemForTesting(MediaSource(url: URL(fileURLWithPath: "/fixture/a.mkv")))
        // The time that the windows of this test take is no wait of the film.
        session.ui.bufferMemory.clock = { 0 }
        for phase: FlayerPhase in [.opening(.startingPlayback), .loading, .playing] {
            session.model.phase = phase
            var places: [CGRect] = []
            for (word, slow) in [(nil, false), (.of(bytesPerSecond: 42_000, quiet: nil), false), (.of(bytesPerSecond: nil, quiet: 12), false), (.waited(for: 12), false),
                                 (.of(bytesPerSecond: nil, quiet: 72), true)] as [(PlayerBufferWord?, Bool)] {
                session.ui.snapshotBufferWord = word
                session.ui.snapshotSlowDrive = slow
                let stage = await RoomPageStage(CenterIndicatorView(session: session).flayerLayoutProbe("card"), size: CGSize(width: 1180, height: 700))
                defer { stage.close() }
                #expect((stage.frames["player.center.buffer"] != nil) == (word != nil), "\(phase)")
                #expect((stage.frames["player.center.slow"] != nil) == slow, "\(phase)")
                let card = try #require(stage.frames["card"])
                places.append(card)
                if let line = stage.frames["player.center.buffer"] { #expect(card.contains(line), "\(phase)") }
                if let advice = stage.frames["player.center.slow"] { #expect(advice.minY > card.maxY && advice.width <= RoomMetrics.playerMessageWidth, "\(phase)") }
            }
            #expect(Set(places.map(\.height)).count == 1 && Set(places.map(\.minY)).count == 1, "\(phase) \(places)")
        }
    }

    /// In the smallest window the sentence would reach into the controls: the block goes up for it, and has done so before the sentence comes.
    @Test(arguments: [CGSize(width: 640, height: 400), CGSize(width: 1180, height: 700)])
    func theRoomOfTheSentenceIsKeptFromTheBeginning(size: CGSize) async throws {
        let fixture = try PlayerChromeFixture(), session = fixture.session
        defer { withExtendedLifetime(fixture) {} }
        var source = MediaSource(url: URL(fileURLWithPath: "/fixture/a.mkv"))
        source.driveID = "quarkfs"
        session.controller.adoptOpenedItemForTesting(source)
        session.model.phase = .loading
        session.ui.snapshotBufferWord = PlayerBufferWord.of(bytesPerSecond: nil, quiet: 72)
        var places: [CGRect] = []
        for slow in [false, true] {
            session.ui.snapshotSlowDrive = slow
            let stage = await RoomPageStage(PlayerMiddle { CenterIndicatorView(session: session).flayerLayoutProbe("card") }, size: size, textScale: 1.3)
            defer { stage.close() }
            let card = try #require(stage.frames["card"]), advice = stage.frames["player.center.slow"]
            places.append(card)
            #expect((advice != nil) == slow)
            #expect(card.minY >= RoomMetrics.playerListTopNarrow)
            if let advice { #expect(advice.minY >= card.maxY && advice.maxY <= size.height - RoomMetrics.playerLineTop) }
        }
        #expect(places[0] == places[1], "\(places)")
    }

    /// The meter of the film before is still there until the engine has the new one.
    @Test func theMeterOfAnotherFilmIsNotRead() async throws {
        let fixture = try PlayerChromeFixture(), session = fixture.session, status = session.bufferStatus
        defer { withExtendedLifetime(fixture) {} }
        session.ui.bufferMemory.clock = { 0 }
        session.model.phase = .loading
        // The other film first: a speed of this one would rightly stand for some seconds more.
        for mine in [false, true] {
            let item = session.controller.generation &+ (mine ? 0 : 1)
            status.begin(generation: item, fileSizeBytes: nil, durationSeconds: nil, usesRemoteCache: true, isPersistentCache: false)
            status.updateRemoteCache(generation: item, upstreamBytesPerSecond: 42_000)
            let stage = await RoomPageStage(CenterIndicatorView(session: session), size: CGSize(width: 640, height: 400))
            defer { stage.close() }
            #expect(isRead(stage, session) == mine)
        }
    }

    /// A minute of waiting, however many waits it takes, with little coming: only then, and not while the film plays between them.
    @Test func onlyAWholeSlowMinuteIsSlow() {
        func slow(_ rate: Double?, seconds: Int, gapEvery: Int = .max) -> Bool {
            var wait = PlayerSlowWait(), now = 0.0
            for second in 0...seconds {
                if second > 0 { now += second.isMultiple(of: gapEvery) ? 30 : 1 }
                wait.note(bytesPerSecond: rate, now: now)
            }
            return wait.isLong(now: now)
        }
        #expect(!slow(40_000, seconds: 59) && slow(40_000, seconds: 60) && slow(0, seconds: 60))
        #expect(!slow(40_000, seconds: 60, gapEvery: 20), "the time in between is not waiting")
        #expect(!slow(40_000, seconds: 67, gapEvery: 20) && slow(40_000, seconds: 68, gapEvery: 20), "the wait of now has to last a little itself")
        #expect(!slow(250_000, seconds: 200) && !slow(nil, seconds: 200))
    }

    /// The drive was slow once. A short wait later says nothing of it, a drive that is fast again neither, and after a while it is forgotten.
    @Test func whatWasSlowOnceIsNotSlowForever() {
        var wait = PlayerSlowWait()
        for second in 0...60 { wait.note(bytesPerSecond: 40_000, now: Double(second)) }
        #expect(wait.isLong(now: 60) && !wait.isLong(now: 90), "it plays")
        var soon = wait
        for second in 90...97 { soon.note(bytesPerSecond: 40_000, now: Double(second)); #expect(!soon.isLong(now: Double(second))) }
        soon.note(bytesPerSecond: 40_000, now: 98)
        #expect(soon.isLong(now: 98), "it is still slow")
        // After a silence the meter climbs to the speed in four seconds, and is read up to a second late.
        for rate in [250_000.0, 1_000_000, 1_500_000, 3_000_000] { for climbs in [false, true] {
            var fast = wait
            for second in 90...110 {
                fast.note(bytesPerSecond: climbs ? rate * min(1, max(0, Double(second - 91) / 4)) : rate, now: Double(second))
                #expect(!fast.isLong(now: Double(second)), "it is fast again: \(rate) \(climbs) \(second)")
            }
        } }
        var late = wait
        for second in 1_800...1_859 { late.note(bytesPerSecond: 40_000, now: Double(second)); #expect(!late.isLong(now: Double(second))) }
        late.note(bytesPerSecond: 40_000, now: 1_860)
        #expect(late.isLong(now: 1_860))
    }

    /// From the readings of the meter to the sentence: silence counts as nothing read, bursts as the speed they make on average, and the next
    /// film begins anew.
    @Test func theReadingsMakeTheSentence() {
        func memory(_ reading: (Int) -> (Double?, TimeInterval?)) -> PlayerBufferMemory {
            let memory = PlayerBufferMemory()
            for second in 0...60 { let (rate, quiet) = reading(second); _ = memory.word(bytesPerSecond: rate, quiet: quiet, item: 1, now: Double(second)) }
            return memory
        }
        let silent = memory { (nil, Double($0)) }
        #expect(silent.isSlow(now: 60))
        #expect(!memory { _ in (nil, nil) }.isSlow(now: 60), "nothing is known")
        #expect(!memory { (500_000, $0 % 4 == 0 ? nil : Double($0 % 4)) }.isSlow(now: 60), "two megabytes every four seconds")
        _ = silent.word(bytesPerSecond: nil, quiet: 61, item: 2, now: 61)
        #expect(!silent.isSlow(now: 61))
    }

    /// A drive that hands over blocks of one size, read as the meter reads them: what came in the last four seconds, over four seconds. Each block
    /// gives the same number, and the line says it each time, then the wait, and is never empty between. A minute of it is slow or not by its mean.
    @Test(arguments: [(1, 10), (2, 5), (1, 4), (1, 1), (4, 10)]) func aDriveThatSendsInBlocksIsToldEachTime(megabytes: Int, every: Int) {
        var now = 100.0
        let status = PlaybackBufferState(clock: { now }), memory = PlayerBufferMemory(), slow = megabytes << 20 < 200_000 * every
        status.readBeatSleep = { try await Task.sleep(for: .seconds(600)) }
        defer { status.reset() }
        status.begin(generation: 1, fileSizeBytes: nil, durationSeconds: nil, usesRemoteCache: true, isPersistentCache: false)
        status.configureReadMeter(enabled: true, fetcher: nil, byteCacheRoute: true)
        status.updateMPV(generation: 1, forwardBytes: nil, cacheSeconds: nil, rawInputBytesPerSecond: nil, cacheSpeedBytesPerSecond: nil, fileSizeBytes: nil,
                         durationSeconds: nil, videoBitrate: nil, audioBitrate: nil, isBuffering: true, cacheEOF: false)
        for second in 0...75 {
            let age = second % every, blocks = (0..<4).filter { second - $0 >= every && (second - $0) % every == 0 }.count
            now = 100 + Double(second)
            status.updateRemoteCache(generation: 1, measurement: .init(sequence: UInt64(second + 1), bytesPerSecond: Double(blocks * megabytes << 20) / 4,
                                                                       waitingSince: now - Double(age)))
            let word = memory.word(of: status, change: nil, item: 1, now: now)
            #expect(word == .of(bytesPerSecond: Double(blocks * megabytes << 20) / 4, quiet: age > 0 ? Double(age) : nil), "\(second)")
            if second >= every { #expect(word != nil, "\(second)") }
            #expect(memory.isSlow(now: now) == (slow && second >= 60), "\(second)")
        }
    }

    /// On the other routes the number is the engine's. After a seek it hands out the old one again, though nothing has come.
    @Test func aSeekDoesNotBringTheOldSpeedBack() {
        var now = 100.0
        let status = PlaybackBufferState(clock: { now }), memory = PlayerBufferMemory()
        status.readBeatSleep = { try await Task.sleep(for: .seconds(600)) }
        defer { status.reset() }
        status.begin(generation: 1, fileSizeBytes: nil, durationSeconds: nil, usesRemoteCache: false, isPersistentCache: false)
        status.configureReadMeter(enabled: true, fetcher: nil)
        func told(_ forward: Int64, at time: Double) -> PlayerBufferWord? {
            now = time
            status.updateMPV(generation: 1, forwardBytes: forward, cacheSeconds: nil, rawInputBytesPerSecond: 2_000_000, cacheSpeedBytesPerSecond: nil,
                             fileSizeBytes: nil, durationSeconds: nil, videoBitrate: nil, audioBitrate: nil, isBuffering: true, cacheEOF: false)
            return memory.word(of: status, change: nil, item: 1, now: time)
        }
        #expect(told(9_000, at: 100)?.isQuiet == false)
        #expect(told(9_000, at: 104)?.isQuiet == true)
        status.noteSeek()
        #expect(told(0, at: 104.5) == nil && status.readBytesPerSecond == 2_000_000 && status.readBeatIsRunning)
        #expect(told(0, at: 106) == nil && told(0, at: 108)?.isQuiet == true)
    }

    /// Shown from what was read, for QuarkFS alone. The block is a new one: what was read before it is known to the player and not to the block,
    /// which a list hides in a small window.
    @Test(arguments: ["quarkfs", "webdav-1"]) func theSentenceComesFromWhatWasRead(driveID: String) async throws {
        let fixture = try PlayerChromeFixture(), session = fixture.session
        defer { withExtendedLifetime(fixture) {} }
        var source = MediaSource(url: URL(fileURLWithPath: "/fixture/a.mkv"))
        source.driveID = driveID
        session.controller.adoptOpenedItemForTesting(source)
        session.model.phase = .loading
        let now = ProcessInfo.processInfo.systemUptime
        for second in 0...61 {
            _ = session.ui.bufferMemory.word(bytesPerSecond: 40_000, quiet: nil, item: session.controller.generation, now: now - 61 + Double(second))
        }
        let stage = await RoomPageStage(CenterIndicatorView(session: session), size: CGSize(width: 1180, height: 700))
        defer { stage.close() }
        #expect((stage.frames["player.center.slow"] != nil) == (driveID == "quarkfs"))
    }

    @Test func onlyQuarkFSIsNamed() {
        #expect(PlayerSlowDriveNote.isShown(slow: true, driveID: "quarkfs") && !PlayerSlowDriveNote.isShown(slow: false, driveID: "quarkfs"))
        #expect(!PlayerSlowDriveNote.isShown(slow: true, driveID: "webdav-1") && !PlayerSlowDriveNote.isShown(slow: true, driveID: nil))
    }

    /// The connection broke in the middle of the film, and the film stopped. What a key does then is refused by the engine, and the
    /// refusal is not said in place of the card that offers 重试.
    @Test func aFilmThatBrokeOffOffersToTryAgain() async throws {
        let fixture = try PlayerChromeFixture(), session = fixture.session
        defer { withExtendedLifetime(fixture) {} }
        session.model.position = 1_122
        session.model.phase = .failed(FlayerError(category: .timeout, message: "broke off", recoveries: [.retry]))
        func card() async throws -> Data {
            let stage = await RoomPageStage(CenterIndicatorView(session: session).flayerLayoutProbe("card").flayerFamilyRoot(.onVideo), size: CGSize(width: 640, height: 400))
            defer { stage.close() }
            let place = stage.frames["card"] ?? .zero
            #expect(place.width > 0 && place.height > 60 && place.maxY <= 400, "\(place)")
            return try #require(try stage.picture().tiffRepresentation)
        }
        let before = try await card()
        session.report(FlayerError(category: .decoderFailure, message: "refused"))
        #expect(try await card() == before)
        session.model.phase = .failed(FlayerError(category: .decoderFailure, message: "refused"))
        #expect(try await card() != before, "another card is another picture")
    }
}
