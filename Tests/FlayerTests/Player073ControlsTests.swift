import AppKit
import SwiftUI
import Testing
@testable import Flayer

/// Inspect the actual values built for each player state, not a second model of the transport.
@Suite("0.8 player chrome controls", .serialized)
@MainActor struct Player073ControlsTests {
    private func children<T>(_ type: T.Type, in value: Any, depth: Int = 0) -> [T] {
        if let match = value as? T { return [match] }
        guard depth < 48 else { return [] }
        let mirror = Mirror(reflecting: value)
        // Do not follow the session, engine, observers or actions. AnyView's erased view, when present,
        // is the one framework box that carries the view we are inspecting.
        if mirror.displayStyle == .class {
            let name = String(reflecting: mirror.subjectType)
            let frameworkBox = (name.hasPrefix("SwiftUI.") || name.hasPrefix("SwiftUICore."))
                && (name.contains("AnyView") || name.contains("ShapeStyle"))
            if !frameworkBox { return [] }
        }
        return mirror.children.flatMap { children(type, in: $0.value, depth: depth + 1) }
    }

    private var live: FlayerLiveState {
        .init(platform: .init(id: "fixture", displayName: "Fixture", brandColorHex: 0),
              roomID: "room", roomTitle: "晴空物语") // l10n-ignore: fixture title
    }

    @Test func theSpeedStandsAfterTheTimeOnlyWhileItIsNotOneAndCanBeChanged() throws {
        let fixture = try PlayerChromeFixture()
        let session = fixture.session
        for width: CGFloat in [527, 528, 759, 760] {
            for isLive in [true, false] {
                for canChangeRate in [true, false] {
                    session.model.live = isLive ? live : nil
                    session.model.capabilities.canChangeRate = canChangeRate
                    for (rate, changed): (Double, Bool) in [(1, false), (1.0005, false), (0.5, true), (1.5, true)] {
                        session.model.rate = rate
                        let row = PlayerRow(session: session, playlist: session.controller.playlist, width: width).body
                        #expect(children(TransportPlayButton.self, in: row).count == 1)
                        #expect(children(SpeedMenu.self, in: row).count == (canChangeRate && changed ? 1 : 0),
                                "width \(width), live \(isLive), canChangeRate \(canChangeRate), rate \(rate)")
                        // At any speed it is in 画面.
                        #expect(children(SpeedWords.self, in: VideoTab(session: session).body).count == 1)
                    }
                }
            }
        }
    }

    @Test(arguments: [CGFloat(1100), 480])
    func mountedLiveSpeedTracksTheWindowAndRateWithoutReplacingTheBar(width: CGFloat) throws {
        let fixture = try PlayerChromeFixture()
        let session = fixture.session
        session.model.live = live
        session.model.capabilities.canChangeRate = true
        session.model.capabilities.canSeek = false
        session.model.rate = 1

        _ = NSApplication.shared
        var frames: [String: CGRect] = [:]
        let root = VStack(spacing: 0) { Spacer(minLength: 0); TransportBarView(session: session) }
            .coordinateSpace(name: "flayerLayoutProbe")
            .environment(\.flayerLayoutProbe) { id, rect in frames[id] = rect }
            .environment(\.flayerSnapshot, FlayerSnapshotContext(standInGlass: true))
            .environment(\.flayerAccessibility, .init(reduceMotion: true, reduceTransparency: true, increaseContrast: false))
        let host = NSHostingView(rootView: root)
        host.sizingOptions = []
        var size = CGSize(width: width, height: 180)
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }

        @MainActor func settle() {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            _ = RunLoop.main.run(mode: .default, before: .distantPast)
            host.layoutSubtreeIfNeeded()
        }
        @MainActor func sample() throws -> Bool {
            settle()
            frames.removeAll()
            // Probes report changes, not disappearance. Moving the bar vertically requests fresh frames
            // from only the controls still present; the same window, width and hosting view stay mounted.
            size.height += 8
            window.setContentSize(size)
            settle()
            let play = try #require(frames["player.transport.play"])
            #expect(play.width > 0 && play.height > 0)
            return (frames["player.transport.speed"]?.width ?? 0) > 0
        }

        #expect(try sample() == false, "no rewind window at 1×")
        session.model.capabilities.canSeek = true
        #expect(try sample() == false, "at 1× it is in the list only, with a window to rewind as well")
        session.model.capabilities.canSeek = false
        #expect(try sample() == false, "the rewind window disappeared")
        session.model.rate = 1.5
        #expect(try sample() == true, "a changed rate must remain reachable without a window")
        session.model.rate = 1
        #expect(try sample() == false, "back at 1× without a window")
    }

    /// Only the page resolver is a fixture. The sliding HLS playlist and silent video segments are local files;
    /// libmpv determines seekability and the session's normal speed action runs through to the engine.
    @Test(.timeLimit(.minutes(1)), .enabled(if: FixtureFFmpeg.shouldRun()))
    func returningToNormalThroughTheRealLivePlayerHidesSpeed() async throws {
        let fixture = try PlayerChromeFixture()
        let session = fixture.session
        let controller = session.controller
        let manifest = fixture.folder.appendingPathComponent("live.m3u8")
        let encoder = try FixtureFFmpeg.makeProcess()
        encoder.arguments = ["-nostdin", "-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i",
                             "color=c=black:size=64x64:rate=2:duration=32", "-an", "-c:v", "mpeg2video", "-g", "8",
                             "-f", "hls", "-hls_time", "4", "-hls_list_size", "6", "-hls_flags", "omit_endlist",
                             "-hls_segment_filename", fixture.folder.appendingPathComponent("seg%d.ts").path, manifest.path]
        try encoder.run()
        encoder.waitUntilExit()
        try #require(encoder.terminationStatus == 0)
        let host = "broadcast.example.com"
        let adapter = QualityFixtureAdapter(host: host, status: .live) {
            [LiveStreamCandidate(id: "local", variantID: "v", label: "fixture", url: manifest,
                                 transport: .hls, container: "m3u8", lineID: "local", height: 64)]
        }
        controller.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [adapter]),
            session: .init(store: LiveSessionStore()), capabilities: .init())
        defer { controller.library.close() }

        @MainActor func waitFor(_ condition: @escaping @MainActor () -> Bool) async throws {
            while !condition() {
                try Task.checkCancellation()
                await FlayerObservation.nextChange { _ = condition() }
            }
        }
        @MainActor func speedIsMounted() throws -> Bool {
            let frames = mounted(TransportBarView(session: session), size: CGSize(width: 1100, height: 140))
            _ = try #require(frames["player.transport.play"])
            return (frames["player.transport.speed"]?.width ?? 0) > 0
        }
        do {
            let page = try #require(URL(string: "https://\(host)/watch/1"))
            try await controller.open(.init(source: .url(page), enginePreference: .mpv))
            let core = try #require(controller.mpv)
            try await waitFor { session.model.phase == .playing && session.model.capabilities.canChangeRate }
            try #require(session.model.live != nil && !session.model.capabilities.canSeek)
            try #require(try await core.propertyFlag("seekable") == false)
            session.setRate(1.5)
            try await waitFor { session.model.rate == 1.5 }
            #expect(try await core.propertyDouble("speed") == 1.5)
            #expect(try speedIsMounted() == true)
            session.setRate(1)
            try await waitFor { session.model.rate == 1 }
            #expect(try await core.propertyDouble("speed") == 1)
            #expect(session.model.rate == 1 && !session.model.capabilities.canSeek)
            #expect(try speedIsMounted() == false, "real session returned to 1× without a rewind window")
        } catch {
            await controller.shutdown()
            throw error
        }
        await controller.shutdown()
    }

    @Test func seekInTheRowAndTheMiniWindowKeepsItsDisabledState() throws {
        let fixture = try PlayerChromeFixture()
        let session = fixture.session
        for seekable in [false, true] {
            session.model.capabilities.canSeek = seekable
            for signs in [children(PlayerSign.self, in: PlayerRow(session: session, playlist: session.controller.playlist, width: 900).body),
                          children(PlayerSign.self, in: MiniChromeView(session: session).body)] {
                let seek = signs.filter { ["gobackward.10", "goforward.10"].contains($0.symbol) }
                #expect(Set(seek.map(\.symbol)) == ["gobackward.10", "goforward.10"])
                #expect(seek.allSatisfy { $0.isEnabled == seekable })
            }
        }
    }

    @Test func pictureInPictureFollowsItsCapabilityAndTheLivePageIsARowOfTheLiveList() throws {
        let fixture = try PlayerChromeFixture()
        let session = fixture.session
        func signs() -> [String] { children(PlayerSign.self, in: PlayerRow(session: session, playlist: session.controller.playlist, width: 900).body).map(\.symbol) }
        session.model.capabilities.canPictureInPicture = true
        #expect(signs().contains("pip.enter"))
        session.model.capabilities.canPictureInPicture = false
        #expect(!signs().contains("pip.enter"))
        session.model.live = live
        #expect(children(PlayerListRow<EmptyView>.self, in: LiveTab(session: session).body).contains { $0.title == FL("打开直播网页") })
    }

    @Test func actualNoticeHasTheCompactFilledActionAndSixPointTrailingInset() throws {
        let data = FlayerActionNoticeData(symbol: "gobackward", text: FL("已跳过片头"), actionTitle: FL("撤销"))
        let view = FlayerActionNoticeBody(data: data).body
        let undo = try #require(children(FlayerPillButton.self, in: view).first { $0.title == data.actionTitle })
        #expect(undo.style == .secondary && undo.size == .compact && !undo.onGlass)
        #expect(FlayerPillButton.fillPaint(style: undo.style, isEnabled: undo.isEnabled, isHovering: false) == .token(.selectedFill))
        #expect(FlayerPillButton.fillPaint(style: undo.style, isEnabled: undo.isEnabled, isHovering: true) == .token(.controlHover))
        let insets = children(EdgeInsets.self, in: view)
        #expect(insets.contains { $0.top == 6 && $0.bottom == 6 && $0.leading == 14 && $0.trailing == 6 })
    }

    @Test func theFactsNameThePlatformAndAirPlayOnlyWhileItPlays() throws {
        let fixture = try PlayerChromeFixture()
        let session = fixture.session
        session.model.live = live
        let route = session.controller.route
        func facts() -> [String] { MediaFacts.now(model: session.model, hdr: nil, route: route).map(\.text) }
        #expect(facts() == ["Fixture"])
        route.update(engine: .avfoundation, videoCodec: nil, externalPlaybackActive: true)
        #expect(facts() == ["Fixture", "AirPlay"])
        // A picture that is brighter than the screen shows says why, as the badge did.
        let presentation = FlayerHDRPresentation()
        presentation.output = .mpvToneMapped
        presentation.reason = "fixture"
        let mapped = MediaFacts.light(.hdr10, shown: presentation)
        #expect(mapped.text == "HDR10 → SDR" && mapped.help == "fixture")
    }

    /// Measure the placed SwiftUI views in a window that is never ordered front.
    private func mounted<V: View>(_ view: V, size: CGSize, textScale: CGFloat = 1) -> [String: CGRect] {
        _ = NSApplication.shared
        var frames: [String: CGRect] = [:]
        let root = view.frame(width: size.width, height: size.height).background(Color.black)
            .coordinateSpace(name: "flayerLayoutProbe")
            .environment(\.flayerLayoutProbe) { id, rect in frames[id] = rect }
            .environment(\.flayerSnapshot, FlayerSnapshotContext(standInGlass: true))
            .environment(\.flayerTextScale, textScale)
            .environment(\.flayerFamily, .onVideo)
            .environment(\.flayerAccessibility, .init(reduceMotion: true, reduceTransparency: true, increaseContrast: false))
            .environment(\.colorScheme, .dark)
        let host = NSHostingView(rootView: root)
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        _ = RunLoop.main.run(mode: .default, before: .distantPast)
        host.layoutSubtreeIfNeeded()
        return frames
    }

    /// The player window's style, content filling the window as `FlayerWindowController` sets it up, never ordered front.
    private func playerWindowBackdrop<V: View>(_ view: V, size: CGSize) -> (safeTop: CGFloat, frame: CGRect?) {
        _ = NSApplication.shared
        var frame: CGRect?
        let host = NSHostingView(rootView: view.environment(\.flayerLayoutProbe) { id, rect in
            if id == "player.audio.background" { frame = rect }
        })
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        _ = RunLoop.main.run(mode: .default, before: .distantPast)
        host.layoutSubtreeIfNeeded()
        return (host.safeAreaInsets.top, frame)
    }

    private func withAudio(_ body: (FlayerSession) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-player-audio-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = try FlayerUITestEnvironment.prepareRoot(in: directory)
        try PlayerChromeFixture.withIsolatedRender(root: root) {
            let fixture = try PlayerChromeFixture()
            let session = fixture.session
            defer { session.controller.library.close() }
            try FlayerPreferencesStore.$scopedStore.withValue(fixture.prefs) {
                session.model.phase = .playing
                session.model.duration = 100
                session.model.position = 10
                session.model.media = .init(title: "雾港的回声", isAudioOnly: true, engine: .mpv, renderer: "fixture") // l10n-ignore: fixture title
                session.ui.options.keepVideoInterfaceForAudio = false
                try body(session)
            }
        }
    }

    @Test func audioHasOneTitleAndKeepsTheChapterAndBadgesWhileVideoAndLiveKeepTheirNames() throws {
        try withAudio { session in
            let title = try #require(session.model.media?.title)
            let chapter = "星环战记" // l10n-ignore: fixture title
            session.model.chapters = [.init(id: 0, title: chapter, start: 0)]
            session.model.currentChapterIndex = 0
            let size = CGSize(width: 1100, height: 200)

            @MainActor func check(_ expectedTitle: String?, absent otherTitle: String? = nil, isLive: Bool = false, showsChapter: Bool = true) {
                let block = PlayerTitleBlock(session: session)
                let frames = mounted(block, size: size)
                let texts = children(Text.self, in: block.body)
                #expect((frames["player.top.title"] != nil) == (expectedTitle != nil))
                if let expectedTitle { #expect(texts.contains(Text(expectedTitle))) }
                if let otherTitle { #expect(!texts.contains(Text(otherTitle))) }
                #expect((frames["player.top.chapter"] != nil) == showsChapter)
                #expect(texts.contains(Text(chapter)) == showsChapter)
                // Nothing before it says what it is, so a word does.
                #expect((frames["player.top.chapterWord"] != nil) == (showsChapter && expectedTitle == nil && !isLive))
                #expect((frames["player.top.live"] != nil) == isLive)
                #expect(texts.contains(Text(FL("正在直播"))) == isLive)
            }

            check(nil, absent: title)
            session.model.currentChapterIndex = nil
            check(nil, absent: title, showsChapter: false)
            session.model.currentChapterIndex = 0

            let miniSize = CGSize(width: 400, height: 225)
            let shortTitle = try #require(mounted(AudioOnlyBackdrop(session: session), size: miniSize)["player.audio.title"])
            #expect(abs(shortTitle.midX - miniSize.width / 2) <= 0.5)
            let reference = Text(title).flayerFont(.heroTitle).lineLimit(1).flayerLayoutProbe("reference.oneLine")
            let oneLine = try #require(mounted(reference, size: miniSize)["reference.oneLine"])
            #expect(abs(shortTitle.height - oneLine.height) <= 0.5)
            session.model.media?.title = Array(repeating: title, count: 20).joined(separator: " · ")
            let longTitle = try #require(mounted(AudioOnlyBackdrop(session: session), size: miniSize)["player.audio.title"])
            #expect(abs(longTitle.height - shortTitle.height) <= 0.5)
            #expect(abs(longTitle.midX - miniSize.width / 2) <= 0.5)
            session.model.media?.title = ""
            #expect(mounted(AudioOnlyBackdrop(session: session), size: miniSize)["player.audio.title"] == nil)
            session.model.media?.title = title

            session.ui.options.keepVideoInterfaceForAudio = true
            check(title)
            session.ui.options.keepVideoInterfaceForAudio = false
            session.model.media?.isAudioOnly = false
            check(title)
            session.model.live = live
            check(live.roomTitle, absent: title, isLive: true)
        }
    }

    @Test func theMountedLiveBarOmitsOnlyTheRoomNameThatTheAudioBackdropAlreadyDraws() throws {
        try withAudio { session in
            session.model.live = live
            let title = live.roomTitle
            let other = "雾港的回声" // l10n-ignore: fixture title
            session.model.chapters = [.init(id: 0, title: other, start: 0)]
            session.model.currentChapterIndex = 0
            let size = CGSize(width: 1100, height: 720)

            for backdropTitle in [title, other, "", "   "] {
                session.model.media?.title = backdropTitle
                let duplicate = backdropTitle == title
                let frames = mounted(PlayerChromeView(session: session), size: size)
                let texts = children(Text.self, in: PlayerTitleBlock(session: session).body)
                #expect((frames["player.audio.title"] != nil) == !backdropTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                #expect((frames["player.top.title"] != nil) == !duplicate)
                #expect(texts.contains(Text(title)) == !duplicate)
                #expect(frames["player.top.live"] != nil && frames["player.top.chapter"] != nil && frames["player.top.badges"] != nil)
                #expect(texts.contains(Text(other)), "the chapter was not mistaken for the duplicate title")
            }
        }
    }

    /// The facts of music are its chapter: they stand beside the back button, over the cover, in every window.
    @Test func theFactsOfMusicStandBesideTheBackButtonOverItsCover() throws {
        try withAudio { session in
            try longAudio(session)
            session.model.chapters = [.init(id: 0, title: "星环战记", start: 0)] // l10n-ignore: fixture title
            session.model.currentChapterIndex = 0
            for height: CGFloat in [368, 400, 480, 720] {
                let frames = mounted(PlayerChromeView(session: session), size: CGSize(width: 1100, height: height))
                let word = try #require(frames["player.top.chapterWord"]), chapter = try #require(frames["player.top.chapter"])
                let back = try #require(frames["player.top.back"]), art = try #require(frames["player.audio.art"])
                #expect(abs(word.minX - (back.maxX + RoomMetrics.playerTitleLead)) < 0.5 && abs(chapter.midY - back.midY) < 2, "\(height): \(word) \(back)")
                #expect(abs(chapter.minX - word.maxX - FlayerFit.textWidth("  ·  ", font: FlayerFit.nsFont(.roomCaption))) < 1.5, "\(height): \(word) \(chapter)")
                #expect(chapter.maxY <= art.minY, "\(height): \(chapter) meets \(art)")
            }
        }
    }

    @Test func twoLineAudioTitleClearsTheMountedChromeAtBothSizesWithoutMovingOnFade() throws {
        try withAudio { session in
            let short = try #require(session.model.media?.title)
            session.model.media?.title = Array(repeating: short, count: 20).joined(separator: " · ")
            session.model.media?.subtitle = "晴空物语" // l10n-ignore: fixture title
            let reference = Text(short + "\n" + short).flayerFont(.heroTitle).lineLimit(2).flayerLayoutProbe("reference.twoLines")
            let twoLines = try #require(mounted(reference, size: CGSize(width: 640, height: 120))["reference.twoLines"])
            for size in [CGSize(width: 640, height: 400), CGSize(width: 1100, height: 720)] {
                for inspectorOpen in [false, true] {
                    session.ui.inspectorVisible = inspectorOpen
                    session.ui.inspectorTab = .info
                    session.ui.chromeVisible = true
                    let frames = mounted(PlayerChromeView(session: session), size: size)
                    let title = try #require(frames["player.audio.title"])
                    let artwork = try #require(frames["player.audio.art"])
                    let column = try #require(frames["player.audio.column"])
                    let background = try #require(frames["player.audio.background"])
                    let top = try #require(frames["player.top.bar"])
                    let transport = try #require(frames["player.transport.line"])
                    let freeWidth = size.width - (inspectorOpen ? PlayerListLayer.column(scale: 1) : 0)
                    #expect(abs(title.height - twoLines.height) <= 1, "the two title lines are never compressed: \(title), reference \(twoLines)")
                    #expect(title.minY > top.maxY && title.maxY < transport.minY, "\(size), inspector \(inspectorOpen): \(title), \(top), \(transport)")
                    #expect(title.minX >= FlayerSpace.xl - 0.5 && title.maxX <= freeWidth - FlayerSpace.xl + 0.5)
                    #expect(abs(column.midX - freeWidth / 2) < 0.5)
                    // In the middle where it fits there; in a low window it moves up from the line, never down.
                    if size.height == 400 { #expect(column.midY <= size.height / 2 + 0.5 && column.minY > top.maxY, "\(column)") }
                    else { #expect(abs(column.midY - size.height / 2) < 0.5) }
                    #expect(abs(title.midX - column.midX) < 0.5 && abs(artwork.midX - column.midX) < 0.5)
                    #expect(abs(background.width - size.width) < 0.5 && abs(background.height - size.height) < 0.5)
                    #expect(artwork.height >= 71.5 && artwork.height <= FlayerMetrics.audioPlaceholder + 0.5)
                    if size.height == 400 { #expect(artwork.height < FlayerMetrics.audioPlaceholder - 1) }
                    session.ui.chromeVisible = false
                    let faded = mounted(PlayerChromeView(session: session), size: size)
                    #expect(faded["player.audio.title"] == title && faded["player.audio.column"] == column)
                }
            }
        }
    }

    @Test func pausedAudioDrawsNoLargeButtonOverTheTitleWhileVideoStillDoes() throws {
        try withAudio { session in
            session.model.phase = .paused
            for size in [CGSize(width: 640, height: 400), CGSize(width: 1100, height: 720)] {
                for inspectorOpen in [false, true] {
                    session.ui.inspectorVisible = inspectorOpen
                    session.ui.inspectorTab = .info
                    session.model.media?.isAudioOnly = true
                    session.ui.options.keepVideoInterfaceForAudio = false
                    let audio = mounted(PlayerChromeView(session: session), size: size)
                    #expect(audio["player.center.play"] == nil, "\(size), inspector \(inspectorOpen)")
                    let title = try #require(audio["player.audio.title"])
                    let transport = try #require(audio["player.transport.line"])
                    #expect(title.maxY < transport.minY)
                    let row = PlayerRow(session: session, playlist: session.controller.playlist, width: size.width).body
                    #expect(children(TransportPlayButton.self, in: row).count == 1)
                    session.ui.options.keepVideoInterfaceForAudio = true
                    #expect(mounted(PlayerChromeView(session: session), size: size)["player.center.play"] != nil)
                    session.ui.options.keepVideoInterfaceForAudio = false
                    session.model.media?.isAudioOnly = false
                    #expect(mounted(PlayerChromeView(session: session), size: size)["player.center.play"] != nil)
                }
            }
        }
    }

    private func longAudio(_ session: FlayerSession) throws {
        let short = try #require(session.model.media?.title)
        session.model.media?.title = Array(repeating: short, count: 20).joined(separator: " · ")
        session.model.media?.subtitle = "晴空物语" // l10n-ignore: fixture title
    }

    @Test func theAudioColumnGivesWayInLowWindowsAndAtLargeTextWithoutMeetingTheChrome() throws {
        try withAudio { session in
            try longAudio(session)
            let short = "雾港的回声" // l10n-ignore: fixture title
            // What the player window leaves of its smallest height below the title bar.
            let window = playerWindowBackdrop(PlayerChromeView(session: session), size: FlayerMetrics.minimumWindow)
            print("player window 640x400: safe area top \(window.safeTop), audio backdrop \(window.frame as Any)")
            #expect(window.safeTop > 0 && abs((window.frame?.height ?? 0) - (400 - window.safeTop)) < 0.5)
            for scale: CGFloat in [1, 1.5] {
                let reference = Text(short + "\n" + short).flayerFont(.heroTitle).lineLimit(2).flayerLayoutProbe("reference")
                let twoLines = try #require(mounted(reference, size: CGSize(width: 640, height: 200), textScale: scale)["reference"])
                for height: CGFloat in [368, 372, 400, 720] {
                    for width: CGFloat in [640, 1100] {
                        for inspectorOpen in [false, true] {
                            session.ui.inspectorVisible = inspectorOpen
                            session.ui.inspectorTab = .info
                            let size = CGSize(width: width, height: height)
                            let frames = mounted(PlayerChromeView(session: session), size: size, textScale: scale)
                            let label: Comment = "\(size), scale \(scale), inspector \(inspectorOpen): \(frames.filter { $0.key.hasPrefix("player.audio") })"
                            let top = try #require(frames["player.top.bar"])
                            let transport = try #require(frames["player.transport.line"])
                            let title = try #require(frames["player.audio.title"])
                            let art = try #require(frames["player.audio.art"])
                            #expect(abs(title.height - twoLines.height) <= 1, label)
                            #expect(art.height >= 71.5 && art.maxY <= title.minY, label)
                            #expect(art.minY >= top.maxY && title.maxY <= transport.minY, label)
                            let subtitle = frames["player.audio.subtitle"]
                            if scale == 1 { #expect(subtitle != nil, label) }
                            if let subtitle { #expect(subtitle.minY >= title.maxY && subtitle.maxY <= transport.minY, label) }
                            if width == 1100 && height == 720 {
                                let column = try #require(frames["player.audio.column"])
                                #expect(abs(column.midY - height / 2) < 0.5, label)
                            }
                        }
                    }
                }
            }
        }
    }

    private func png(width: Int, height: Int) throws -> Data {
        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                                                samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        return try #require(rep.representation(using: .png, properties: [:]))
    }

    @Test func aWideCoverKeepsTheNormalGapAndTheColumnStaysCentred() throws {
        try withAudio { session in
            session.model.media?.subtitle = "晴空物语" // l10n-ignore: fixture title
            session.ui.inspectorVisible = false
            let size = CGSize(width: 1100, height: 720)
            for (width, height) in [(320, 180), (200, 200)] {
                session.model.media?.artwork = try png(width: width, height: height)
                let frames = mounted(PlayerChromeView(session: session), size: size)
                let art = try #require(frames["player.audio.art"])
                let title = try #require(frames["player.audio.title"])
                let subtitle = try #require(frames["player.audio.subtitle"])
                let column = try #require(frames["player.audio.column"])
                #expect(abs(art.height - art.width * CGFloat(height) / CGFloat(width)) < 1, "\(art)")
                #expect(abs(art.width - FlayerMetrics.audioArtworkMax) < 0.5, "\(art)")
                #expect(abs(title.minY - art.maxY - FlayerSpace.pill) < 0.5, "\(art) \(title)")
                #expect(abs(art.minY - column.minY) < 0.5 && abs(subtitle.maxY - column.maxY) < 0.5)
                #expect(abs((art.minY + subtitle.maxY) / 2 - size.height / 2) < 0.5, "\(art) \(subtitle)")
            }
        }
    }

    /// The title is one line from the back button to the margin; of that a long chapter has its share and no more.
    @Test func theTitleTruncatesBetweenTheBackButtonAndTheMargin() throws {
        let fixture = try PlayerChromeFixture()
        let session = fixture.session
        session.model.phase = .playing
        let long = Array(repeating: "雾港的回声", count: 40).joined(separator: " · ") // l10n-ignore: fixture title
        session.model.media = .init(title: long, isAudioOnly: false, engine: .mpv, renderer: "fixture")
        for width: CGFloat in [640, 760, 1100] {
            session.ui.inspectorVisible = false
            let frames = mounted(PlayerChromeView(session: session), size: CGSize(width: width, height: 400))
            let title = try #require(frames["player.top.title"]), line = try #require(frames["player.transport.line"])
            let back = try #require(frames["player.top.back"])
            #expect(title.minX == back.maxX + RoomMetrics.playerTitleLead, "\(title)")
            // A shortened name is whole letters: less than one of them is left over.
            #expect(title.maxX <= width - RoomMetrics.playerMargin && title.maxX > width - RoomMetrics.playerMargin - 24, "\(title)")
            #expect(abs(title.midY - back.midY) < 1 && title.height < 32 && title.maxY <= line.minY, "\(title) \(back) \(line)")
        }
        // With a long chapter each has its share, and the facts after the chapter stay whole.
        session.model.chapters = [.init(id: 0, title: long, start: 0)]
        session.model.currentChapterIndex = 0
        session.model.media?.height = 1080
        for width: CGFloat in [640, 1100] {
            let frames = mounted(PlayerChromeView(session: session), size: CGSize(width: width, height: 400))
            let title = try #require(frames["player.top.title"]), chapter = try #require(frames["player.top.chapter"]), badges = try #require(frames["player.top.badges"])
            let room = width - RoomMetrics.playerMargin - title.minX, share = (room * RoomMetrics.playerFactsShare).rounded(.down)
            #expect(abs(chapter.minX - title.maxX - RoomMetrics.playerTitleGap) < 1 && badges.minX >= chapter.maxX - 0.5 && badges.width > 40, "\(title) \(chapter) \(badges)")
            #expect(badges.maxX - chapter.minX <= share + 0.5 && badges.maxX - chapter.minX > share - 20, "\(share): \(chapter) \(badges)")
            #expect(badges.maxX - title.minX <= room && badges.maxX - title.minX > room - 24, "less than a letter is left over: \(title) \(badges)")
        }
    }

    /// What the name and the facts get of a line.
    @Test func theNameAndItsFactsShareTheLine() {
        func split(_ room: CGFloat, name: CGFloat, facts: CGFloat, taken: @escaping (CGFloat) -> CGFloat = { $0 }) -> [CGFloat] {
            let split = PlayerTitleLine.split(room, gap: 12, name: name, facts: facts, taken: taken)
            return [split.name, split.offered, split.taken]
        }
        #expect(split(500, name: 100, facts: 80) == [100, 80, 80], "both have room")
        #expect(split(500, name: 900, facts: 80) == [408, 80, 80], "a long name leaves the facts whole")
        #expect(split(500, name: 900, facts: 400) == [263, 225, 225], "long facts have their share")
        #expect(split(500, name: 100, facts: 900) == [100, 388, 388], "and what a short name leaves")
        #expect(split(500, name: 900, facts: 400) { min($0, 150) } == [338, 225, 150], "what they do not take is the name's")
        #expect(split(500, name: 900, facts: 400) { _ in 0 } == [500, 225, 0], "without facts there is no gap")
        #expect(split(500, name: 480, facts: 0) == [480, 0, 0])
    }

    /// A translation says what it does beside the facts, in words, in every language and text size.
    @Test(arguments: [(FlayerL10n.Language.zhHans, CGFloat(1)), (.de, 1), (.de, 1.5)])
    func aTranslationUnderWayOrFailedIsSaidBesideTheFacts(language: FlayerL10n.Language, textScale: CGFloat) throws {
        let failed = FlayerTranslationJob.State.failed(.init(category: .network, message: "fixture"))
        try FlayerL10n.$override.withValue(language) {
            let fixture = try PlayerChromeFixture()
            let session = fixture.session
            session.model.phase = .playing
            session.model.media = .init(title: "晴空物语", isAudioOnly: false, height: 1080, engine: .mpv, renderer: "fixture") // l10n-ignore: fixture title
            for state in [FlayerTranslationJob.State.running, .preparing, failed] {
                let job = FlayerTranslationJob(sourceName: "fixture.srt", engine: .apple, targetLanguage: "zh-Hans", mode: .translatedOnly,
                                               completedSegments: 42, totalSegments: 100, state: state)
                session.model.translationJobs = [job]
                let note = TranslationNote.note(job)
                #expect(note.failed == (state == failed) && !note.text.isEmpty)
                if state == failed { #expect(note.help == "fixture") }
                var whole: CGFloat = 0
                for width: CGFloat in [1100, 640] {
                    let frames = mounted(PlayerChromeView(session: session), size: CGSize(width: width, height: 400), textScale: textScale)
                    let words = try #require(frames["player.top.translation"]), title = try #require(frames["player.top.title"])
                    #expect(words.maxX <= width - RoomMetrics.playerMargin + 0.5 && abs(title.width - FlayerFit.textWidth("晴空物语", font: FlayerFit.nsFont(.roomWord, scale: textScale))) < 2, "both whole: \(title) \(words)")
                    if width == 1100 {
                        let badges = try #require(frames["player.top.badges"])
                        #expect(words.minX >= badges.maxX, "\(words) \(badges)")
                        whole = words.maxX - title.minX
                    }
                    // Exactly where there is no room for all three the facts give way to the translation.
                    let fits = title.minX + whole <= width - RoomMetrics.playerMargin
                    #expect((frames["player.top.badges"] != nil) == fits, "\(width): \(title) \(whole)")
                    #expect(fits ? words.maxX == title.minX + whole : abs(words.minX - title.maxX - RoomMetrics.playerTitleGap) < 1, "\(width): \(title) \(words)")
                }
            }
        }
    }

    @Test func idleClockAndTimelineAreSeparatedAndTheRemainingTimeHasItsSign() throws {
        let fixture = try PlayerChromeFixture()
        let session = fixture.session
        session.model.duration = 100
        session.model.position = 85
        let now = Date(timeIntervalSinceReferenceDate: 12345)
        let content = BriefInfoView(session: session).content(at: now)
        #expect(children(Text.self, in: content).contains(Text(FlayerFormat.time(85) + " / " + FlayerFormat.time(100))))
        #expect(!children(Rectangle.self, in: content).isEmpty)
        let roles = children(FlayerToken.self, in: content).map(\.role)
        #expect(roles.contains(.hairlineStrong), "divider uses the strong hairline")
        #expect(roles.contains(.textSecondary), "clock is secondary to the inherited primary timecode")
        #expect(children(Text.self, in: content).contains(Text(FlayerFileFacts.clock(now))))
        #expect(children(CGFloat.self, in: content).contains(0.5) && children(CGFloat.self, in: content).contains(10))
        for position: Double in [85, 101] {
            session.model.position = position
            let expected = "-" + FlayerFormat.time(max(100 - position, 0))
            #expect(PlayerClock.end(position: position, duration: 100, remaining: true) == expected)
        }
        session.model.live = live
        let liveStatus = BriefInfoView(session: session).content(at: now)
        #expect(children(Text.self, in: liveStatus).contains(Text(FL("直播"))))
    }

    @Test func idleCapsuleAndOSDUseTheirNewTopInsetsWithoutMovingTheLeftEdge() {
        #expect(FlayerMetrics.hudTopInsetWithoutChrome == 16)
        #expect(FlayerActionNoticeRules.top(osdHeight: nil) == 64)
        #expect(FlayerActionNoticeRules.top(osdHeight: 36) == 108)
        #expect(FlayerActionNoticeRules.leadingInset == 20)
    }

    @Test func miniAudioBackdropFitsOpeningAndMinimumSizesAcrossScalesAndArtwork() throws {
        let coverImage = NSImage(size: NSSize(width: 240, height: 240), flipped: false) { rect in
            NSColor.systemTeal.setFill()
            rect.fill()
            return true
        }
        let coverPNG = try #require(coverImage.tiffRepresentation)
        try withAudio { session in
            session.ui.isMiniMode = true
            let longTitle = "时轨之门：星环战记与晴空物语的雾港回声交响曲全集"
            let subtitle = "雾港的回声 · 第一乐章"
            for withCover in [true, false] {
                session.model.media = .init(title: longTitle, subtitle: subtitle, isAudioOnly: true,
                                            engine: .mpv, renderer: "fixture", artwork: withCover ? coverPNG : nil)
                for size in [CGSize(width: 400, height: 225), CGSize(width: 320, height: 140)] {
                    for textScale: CGFloat in [1, 1.5] {
                        let frames = mounted(PlayerChromeView(session: session), size: size, textScale: textScale)
                        let bounds = CGRect(origin: .zero, size: size)
                        let context: Comment = "cover=\(withCover) size=\(size) scale=\(textScale) frames=\(frames)"
                        let art = try #require(frames["player.audio.art"], context)
                        let title = try #require(frames["player.audio.title"], context)
                        #expect(art.minX >= bounds.minX - 0.5 && art.maxX <= bounds.maxX + 0.5, context)
                        #expect(art.minY >= bounds.minY - 0.5 && art.maxY <= bounds.maxY + 0.5, context)
                        #expect(art.width >= 71.5 && art.height >= 71.5, context)
                        #expect(title.minX >= bounds.minX - 0.5 && title.maxX <= bounds.maxX + 0.5, context)
                        #expect(title.minY >= bounds.minY - 0.5 && title.maxY <= bounds.maxY + 0.5, context)
                        #expect(title.minY >= art.maxY - 0.5, context)
                        if let sub = frames["player.audio.subtitle"] {
                            #expect(sub.minX >= bounds.minX - 0.5 && sub.maxX <= bounds.maxX + 0.5, context)
                            #expect(sub.minY >= bounds.minY - 0.5 && sub.maxY <= bounds.maxY + 0.5, context)
                            #expect(sub.minY >= title.maxY - 0.5, context)
                        }
                        if size.height == 225 {
                            #expect(frames["player.audio.subtitle"] != nil, context)
                        } else if textScale > 1 {
                            #expect(frames["player.audio.subtitle"] == nil, context)
                        }
                    }
                }
            }
        }
    }

    /// Everything of the row stays inside the window and apart from its neighbours, whatever is on and however large the text is.
    @Test func theRowFitsInEveryWindowAtEveryTextSize() throws {
        let fixture = try PlayerChromeFixture()
        let session = fixture.session
        session.model.phase = .playing
        session.model.media = .init(title: "时轨之门", isAudioOnly: false, engine: .mpv, renderer: "fixture") // l10n-ignore: fixture title
        session.model.duration = 36_000
        session.model.position = 12_345
        session.model.capabilities.canSeek = true
        session.model.capabilities.canChangeRate = true
        session.model.capabilities.canPictureInPicture = true
        session.model.rate = 1.5
        session.ui.routePickerRevealed = true
        session.controller.playlist.add(contentsOf: ["a", "b"].map { MediaSource(url: URL(fileURLWithPath: "/fixture/\($0).mkv")) })
        for language in [FlayerL10n.Language.zhHans, .de] {
            try FlayerL10n.$override.withValue(language) {
                for scale: CGFloat in [1, 1.25, 1.5] {
                    for width: CGFloat in [500, 640, 760, 1100] {
                        let frames = mounted(PlayerChromeView(session: session), size: CGSize(width: width, height: 400), textScale: scale)
                        let context: Comment = "\(language) \(scale) \(width): \(frames.filter { $0.key.hasPrefix("player.transport") })"
                        let line = try #require(frames["player.transport.line"], context)
                        #expect(abs(line.minX - 32) < 0.5 && abs(line.maxX - (width - 32)) < 0.5, context)
                        #expect(line.minY <= 400 - 90 && line.minY > 400 - 150, context)
                        if width >= 640, scale == 1 { #expect(frames["player.transport.seekBack"] != nil, context) }
                        let words = frames.filter { $0.key.hasPrefix("player.transport.word.") }
                        #expect(frames["player.transport.options"] != nil || words.count == 4, context)
                        if width == 1100, scale == 1 { #expect(words.count == 4, context) }
                        if width == 500 { #expect(words.isEmpty, context) }
                        #expect(frames["player.transport.volume"] != nil, context)
                        let parts = ["previous", "seekBack", "play", "seekForward", "next", "elapsed", "duration", "speed", "airPlay", "volume", "volumeRoom", "pip", "fullscreen", "options"]
                            .compactMap { frames["player.transport." + $0] } + words.map(\.value)
                        for part in parts { #expect(part.minX >= -0.5 && part.maxX <= width + 0.5, context) }
                        for (left, right) in zip(parts.sorted { $0.minX < $1.minX }, parts.sorted { $0.minX < $1.minX }.dropFirst()) {
                            #expect(left.maxX <= right.minX + 0.5, context)
                        }
                    }
                }
            }
        }
    }
}
