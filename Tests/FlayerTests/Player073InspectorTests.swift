import AppKit
import SwiftUI
import Testing
@testable import Flayer

@Suite("Player 073: inspector, information and player line panel", .serialized)
@MainActor struct Player073InspectorTests {
    /// This is a borderless host that is never ordered on screen. No production account, player or service is contacted.
    private func hosted<V: View, R>(_ view: V, _ size: CGSize,
                                    afterFirstLayout: ((NSView) -> Void)? = nil,
                                    inspect: (NSView, [String: CGRect]) throws -> R) rethrows -> R {
        _ = NSApplication.shared
        var frames: [String: CGRect] = [:]
        let root = view.frame(width: size.width, height: size.height).background(Color.black)
            .coordinateSpace(name: "flayerLayoutProbe")
            .environment(\.flayerLayoutProbe) { name, frame in frames[name] = frame }
            .environment(\.flayerHoverOverride, false)
            .environment(\.flayerTextScale, 1)
            .environment(\.flayerFamily, .onVideo)
            .environment(\.flayerAccessibility, FlayerAccessibilityOverride(reduceMotion: true, reduceTransparency: true, increaseContrast: false))
            .environment(\.colorScheme, .dark)
        let host = NSHostingView(rootView: root)
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        _ = RunLoop.main.run(mode: .default, before: .distantPast)
        host.layoutSubtreeIfNeeded()
        if let afterFirstLayout { afterFirstLayout(host) }
        window.displayIfNeeded()
        _ = RunLoop.main.run(mode: .default, before: .distantPast)
        host.layoutSubtreeIfNeeded()
        return try inspect(host, frames)
    }

    /// Start with an isolated render root, ephemeral database, in-memory defaults and the bundled generated media fixture.
    private func withPlayingFixture(_ body: (FlayerRenderFixture) throws -> Void) throws {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-073-inspector-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let root = try FlayerUITestEnvironment.prepareRoot(in: work)
        try PlayerChromeFixture.withIsolatedRender(root: root) {
            let preferences = FlayerPreferencesStore(fileURL: FlayerPreferencesStore.fileURL)
            try FlayerPreferencesStore.$scopedStore.withValue(preferences) {
                let fixture = try FlayerRenderFixture(work: work)
                defer { fixture.library.close() }
                fixture.apply(.playing)
                try body(fixture)
            }
        }
    }

    @Test func narrowAndWideInspectorUseTheWindowInsetAndKeepTheBottomPaddingInsideTheScroll() throws {
        try withPlayingFixture { fixture in
            fixture.session.ui.inspectorVisible = true
            fixture.session.ui.inspectorTab = .info
            for size in [CGSize(width: 1100, height: 720), CGSize(width: 640, height: 400)] {
                try hosted(PlayerChromeView(session: fixture.session), size) { _, frames in
                    let panel = try #require(frames["player.inspector"])
                    let content = try #require(frames["player.inspector.content"])
                    let last = try #require(frames["player.inspector.lastContent"])
                    // From over the row of words upwards, as high as it needs and never over the back button. In a low window it has the
                    // whole height, beside that button.
                    let isLow = size.height < 460
                    #expect(abs(panel.maxY - (isLow ? size.height : size.height - 110)) < 0.5)
                    #expect(panel.minY >= (isLow ? 12 : 84) - 0.5 && (!isLow || panel.minX > 130))
                    #expect(abs(panel.maxX - (size.width - 32)) < 0.5)
                    #expect(abs(content.maxY - last.maxY - (isLow ? 16 : 36)) < 0.5)
                    #expect(abs(content.minY - last.minY) < 0.5)
                }
            }
        }
    }

    /// What a row sets is written in one size in every list, whatever control stands beside it.
    @Test func theTitlesOfTheRowsOfAllListsHaveOneSize() throws {
        #expect(PlayerListTitle.style == .roomLine)
        try withPlayingFixture { fixture in
            let session = fixture.session, width = InspectorFit.contentWidth(textScale: 1)
            let line = try hosted(Text(verbatim: "Ag").flayerFont(PlayerListTitle.style).flayerLayoutProbe("line"), CGSize(width: 200, height: 60)) { _, frames in try #require(frames["line"]).height }
            @MainActor func check(_ list: some View, _ titles: [String]) throws {
                let rows = VStack(alignment: .leading, spacing: 0) { list }.frame(width: width, alignment: .topLeading).fixedSize(horizontal: false, vertical: true)
                try hosted(rows, CGSize(width: width, height: 2400)) { _, frames in
                    for title in titles {
                        let place = try #require(frames["player.list.title." + title], "\(title)")
                        #expect(abs(place.height - line) < 1 && abs(place.width - PlayerListTitle.width(title, scale: 1)) < 1.5, "\(title): \(place), one line is \(line)")
                    }
                }
            }
            try check(AudioTab(session: session), [FL("音频延迟"), FL("变速时保持音高"), FL("启用均衡器")])
            try check(SubtitleTab(session: session), [FL("字幕延迟")])
            let store = FlayerPreferencesStore.shared
            for (mode, title) in [(PictureEffectMode.anime, FL("动画方案")), (.sharp, FL("锐化强度"))] {
                store.value.pictureEffects.mode = mode
                try check(PictureEffectInspectorSection(session: session, store: store), [FL("画面效果"), title])
            }
            // The things of the playlist and what stands over them: as lines, and with pictures and as many lines of details as can be chosen.
            let playlist = session.controller.playlist, names = ["alpha", "beta", "gamma"], chosen = session.ui.options.playlistStyle
            defer { session.ui.options.playlistStyle = chosen }
            playlist.removeAll()
            playlist.add(contentsOf: names.map { MediaSource(url: URL(fileURLWithPath: "/fixture/\($0).mkv")) })
            for style in 0...7 where style != 1 {
                session.ui.options.playlistStyle = style
                try check(PlaylistTab(session: session, playlist: playlist), [FL("上一个"), FL("下一个")] + playlist.items.map(\.displayTitle))
            }
            let source = AudioEffectFixtureSource(device: AudioEffectFixtureSource.airPods, content: AudioEffectFixtureSource.film51)
            source.measured = AudioMeasuredLoudness(shortTerm: -20, spread: 3)
            let always = [FL("模式", context: "audio effect"), try #require(source.inspectorState.device).name, FL("当前响度")]
            for (mode, titles) in [(AudioEffectMode.smart, []), (.night, [FL("强度")]),
                                   (.custom, [FL("音色"), FL("夜间"), FL("人声", context: "audio effect"), FL("音量标准化"), FL("耳机环绕"), FL("按设备校正")])] {
                source.settings.mode = mode
                try check(AudioEffectInspectorSection(source: source, openAudioSettings: {}), always + titles)
            }
        }
    }

    /// Where a pixel of the picture of `host` is lit, in points: any light at all, or only a colour (the ink of the film; the words are grey).
    private func lit(_ host: NSView, colourOnly: Bool = false) throws -> [CGPoint] {
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let picture = try #require(rep.cgImage), wide = picture.width, high = picture.height
        var bytes = [UInt8](repeating: 0, count: wide * high * 4)
        let context = try #require(CGContext(data: &bytes, width: wide, height: high, bitsPerComponent: 8, bytesPerRow: wide * 4,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(picture, in: CGRect(x: 0, y: 0, width: wide, height: high))
        let scale = CGFloat(wide) / host.bounds.width
        var found: [CGPoint] = []
        for y in 0..<high {
            for x in 0..<wide {
                let i = (y * wide + x) * 4, most = max(bytes[i], bytes[i + 1], bytes[i + 2]), least = min(bytes[i], bytes[i + 1], bytes[i + 2])
                if colourOnly ? most - least > 50 : most > 5 { found.append(CGPoint(x: CGFloat(x) / scale, y: CGFloat(y) / scale)) }
            }
        }
        return found
    }

    /// The bare words at the right end of a heading end where the values under them end.
    @Test(arguments: FlayerL10n.Language.allCases) func theWordsAtTheEndOfAHeadingEndWithTheValues(language: FlayerL10n.Language) throws {
        try FlayerL10n.$override.withValue(language) {
            try withPlayingFixture { fixture in
                let width = InspectorFit.contentWidth(textScale: 1), size = CGSize(width: width, height: 1400)
                @MainActor func end(_ list: some View, _ title: String) throws -> CGFloat {
                    try hosted(VStack(alignment: .leading, spacing: 0) { list }.frame(width: width, height: 1400, alignment: .topLeading), size) { _, frames in
                        try #require(frames["flayer.pill.label." + title], "\(language) \(title)").maxX
                    }
                }
                let reset = try end(VideoTab(session: fixture.session), FL("全部重置"))
                #expect(abs(reset - width) < 0.6, "\(language): \(reset) of \(width)")
                let skip = VodSkipRules.data(markers: VodSkipPoints(introEnd: 90), unreadable: false, isVod: true, episodeNumber: 1, draft: nil,
                                             showsMidroll: false, isPersistent: true, menu: VodSkipMenuState())
                let clear = try end(VodSkipPointsBody(data: skip), FL("清除"))
                #expect(abs(clear - width) < 0.6, "\(language): \(clear) of \(width)")
            }
        }
    }

    /// A picture that nobody has changed has no colour on any of its sliders; a zoom has it between 100 % and the knob.
    @Test func theColourOfThePictureSlidersSaysThatSomethingIsChanged() throws {
        try withPlayingFixture { fixture in
            let session = fixture.session, width = InspectorFit.contentWidth(textScale: 1)
            let before = session.ui.video
            defer { session.ui.video = before }
            @MainActor func coloured(_ zoom: Double) throws -> [CGPoint] {
                session.ui.video = FlayerVideoAdjustments()
                session.ui.video.zoom = zoom
                return try hosted(VStack(alignment: .leading, spacing: 0) { VideoTab(session: session) }.frame(width: width, height: 1000, alignment: .topLeading),
                                  CGSize(width: width, height: 1000)) { host, _ in try lit(host, colourOnly: true) }
            }
            #expect(try coloured(1).isEmpty, "nothing is changed")
            let larger = try coloured(2), smaller = try coloured(0.6)
            let from = try #require(larger.map(\.x).min()), to = try #require(larger.map(\.x).max())
            let least = try #require(smaller.map(\.x).min()), most = try #require(smaller.map(\.x).max())
            #expect(to - from > 40, "from 100 % to the knob at 200 %: \(from) to \(to)")
            #expect(least < most && most <= from + 1.5, "a smaller picture has it on the other side of 100 %: \(least) to \(most), 100 % is at \(from)")
        }
    }

    /// A note of the lists is words on the picture: no plate under it, and its glyph stands on the edge of the titles.
    @Test func aNoteOfTheListsHasNoPlate() throws {
        let size = CGSize(width: 320, height: 60)
        for prefixed in [true, false] {
            let note = InspectorStatusLine(text: "Ag", prefixed: prefixed).frame(width: size.width, height: size.height, alignment: .topLeading)
            let points = try hosted(note, size) { host, _ in try lit(host) }
            let left = try #require(points.map(\.x).min()), right = try #require(points.map(\.x).max())
            #expect(left < 2 && right < 160, "\(left) to \(right) of \(size.width)")
            #expect(right > FlayerMetrics.inspectorStatusGlyph + FlayerSpace.sm + 4, "the words are there, not the glyph alone: \(right)")
        }
    }

    /// A long name beside a slider has its whole width in every language: at its least value the knob does not stand on the last letter.
    @Test(arguments: FlayerL10n.Language.allCases) func theNameOfASliderHasItsWholeWidth(language: FlayerL10n.Language) throws {
        try FlayerL10n.$override.withValue(language) {
            for title in [FL("降噪"), FL("饱和度"), FL("底部边距"), FL("显示区域")] {
                let row = PlayerSliderRow(title: title, value: .constant(0), range: 0...100, defaultValue: 0)
                try hosted(row, CGSize(width: InspectorFit.contentWidth(textScale: 1), height: 80)) { _, frames in
                    let place = try #require(frames["player.list.title." + title], "\(title)")
                    let words = PlayerListTitle.width(title, scale: 1)
                    #expect(place.width > words - 1.5, "\(language) \(title): \(place.width) of \(words)")
                }
            }
        }
    }

    @Test func linePanelShowsEpisodesBeforeLinesOnlyForASeriesAndPadsTheScrollNotTheSheet() throws {
        try withPlayingFixture { fixture in
            for count in [1, 3] {
                let episodes = (1...count).map { VodEpisode(number: $0, label: String($0), streamURL: URL(string: "https://media.example.invalid/\($0).m3u8")!) }
                let source = VodSource(name: "A", baseURL: URL(string: "https://source.example.invalid")!, enabled: true)
                let offer = VodOffer(source: source, vodID: "1", title: "时轨之门", lines: [VodPlayLine(index: 0, name: "A", episodes: episodes)], detailLoaded: true) // l10n-ignore
                let title = VodTitle(id: "t", titleKey: "k", title: "时轨之门", offers: [offer]) // l10n-ignore
                fixture.session.snapshotVodDetail = VodDetailFixture(data: VodDetailData(title: title), poster: nil)
                try hosted(VodLinePanel(session: fixture.session), CGSize(width: 900, height: 650)) { _, frames in
                    let lines = try #require(frames["player.lines.lines"])
                    let view = try #require(frames["player.lines.viewport"])
                    let sheet = try #require(frames["player.lines.sheet"])
                    let content = try #require(frames["player.lines.content"])
                    let last = try #require(frames["player.lines.lastContent"])
                    #expect(abs(view.maxY - sheet.maxY) < 0.5 && abs(content.maxY - last.maxY - 24) < 0.5)
                    #expect(abs(view.minX - sheet.minX) < 0.5 && abs(view.maxX - sheet.maxX) < 0.5)
                    #expect(abs(lines.minX - sheet.minX - 24) < 0.5)
                    if count == 1 {
                        #expect(frames["player.lines.episodes"] == nil)
                    } else {
                        let episodes = try #require(frames["player.lines.episodes"])
                        #expect(episodes.maxY <= lines.minY)
                    }
                    #expect(!fixture.session.hasVodLoaded)
                }
            }
        }
    }

    private func longSeries() -> VodDetailData {
        let episodes = (1...50).map { n in
            VodEpisode(number: n, label: String(n), streamURL: URL(string: "https://media.example.invalid/\(n).m3u8")!)
        }
        let source = VodSource(name: "A", baseURL: URL(string: "https://source.example.invalid")!, enabled: true)
        let offer = VodOffer(source: source, vodID: "1", title: "时轨之门", lines: [VodPlayLine(index: 0, name: "A", episodes: episodes)], detailLoaded: true) // l10n-ignore
        let title = VodTitle(id: "t", titleKey: "k", title: "时轨之门", offers: [offer]) // l10n-ignore
        var data = VodDetailData(title: title)
        data.reasons = [.init(sourceID: source.id, line: VodDetailRules.selection(offer, offer.lines[0]),
                              eligible: true, reason: .chosen, rank: 1, rankScorePercent: 100,
                              healthPercent: 100, resolutionHeight: nil, bitrate: nil, episodeCount: episodes.count, fluencyBand: nil)]
        return data
    }

    @Test func playerPanelAloneUsesTheSmallerTwoHeadings() throws {
        try withPlayingFixture { fixture in
            let data = longSeries()
            fixture.session.snapshotVodDetail = VodDetailFixture(data: data, poster: nil)
            let size = CGSize(width: 950, height: 1100)
            @MainActor func sizes<V: View>(_ view: V) throws -> [CGFloat] {
                try hosted(view, size) { _, frames in
                    let lines = try #require(frames["vod.heading.lines"])
                    let episodes = try #require(frames["vod.heading.episodes"])
                    return [lines.height, episodes.height]
                }
            }
            let panel = try sizes(VodLinePanel(session: fixture.session))
            let page = try sizes(VodDetailBody(data: data, actions: .init()))
            @MainActor func reference(_ style: FlayerTextStyle) throws -> [CGFloat] {
                try sizes(VStack {
                    VodSectionHeading(title: FL("线路", context: "section"), titleStyle: style).flayerLayoutProbe("vod.heading.lines")
                    VodSectionHeading(title: FL("选集"), caption: VodDetailRules.episodeSummary(data), titleStyle: style)
                        .flayerLayoutProbe("vod.heading.episodes")
                })
            }
            let panelReference = try reference(.title), pageReference = try reference(.roomShelf)
            #expect(panel == panelReference && page == pageReference && zip(panel, page).allSatisfy { $0 < $1 })
            #expect(!fixture.session.hasVodLoaded)
        }
    }

    @Test func fiftyEpisodesOpenAtTheRequestedSectionEvenWhenReasonsArriveAfterLayout() throws {
        try withPlayingFixture { fixture in
            let session = fixture.session
            FlayerPreferencesStore.shared.value.vodEnabled = true
            FlayerPreferencesStore.shared.value.setVodOptIn(.sourceExplanations, to: true)
            for (requested, late) in [(false, false), (true, false), (true, true)] {
                let ready = longSeries()
                var initial = ready
                if late { initial.reasons = nil }
                session.snapshotVodDetail = VodDetailFixture(data: initial, poster: nil)
                session.ui.vodPlayback.episodeNumber = 0
                session.ui.vodPlayback.linePanelShowsReasons = requested
                let size = CGSize(width: 900, height: 420)
                try hosted(VodLinePanel(session: session), size, afterFirstLayout: { _ in
                    guard late else { return }
                    // The synthetic decisions become available *after* mounting. Changing the episode notifies
                    // the same observation that drives the live adapter, without loading any provider.
                    session.snapshotVodDetail = VodDetailFixture(data: ready, poster: nil)
                    session.ui.vodPlayback.episodeNumber = 1
                }) { host, frames in
                    let viewport = try #require(frames["player.lines.viewport"])
                    let reason = try #require(frames["player.lines.reasons"])
                    let episodes = try #require(frames["vod.heading.episodes"])
                    let scroll = try #require(verticalScroll(in: host)), doc = try #require(scroll.documentView)
                    #expect(doc.bounds.height > scroll.contentSize.height)
                    if requested {
                        #expect(reason.height > 0 && reason.minY >= viewport.minY - 1 && reason.minY < viewport.maxY - 1,
                                "requested \(requested) late \(late): heading \(reason), viewport \(viewport)")
                        let bottom = doc.isFlipped ? doc.bounds.maxY - scroll.documentVisibleRect.maxY : scroll.documentVisibleRect.minY
                        #expect(abs(reason.minY - viewport.minY) <= 1 || abs(bottom) <= 1, "top-aligned or scrolled as far as possible")
                        #expect(episodes.maxY < viewport.minY)
                    } else {
                        #expect(episodes.minY >= viewport.minY - 1 && episodes.maxY <= viewport.maxY && reason.minY >= viewport.maxY)
                    }
                    #expect(!session.hasVodLoaded)
                }
            }
        }
    }

    @Test func theJumpToTheReasonsWaitsForThePlayListsAndHappensOnce() throws {
        try withPlayingFixture { fixture in
            let session = fixture.session
            FlayerPreferencesStore.shared.value.vodEnabled = true
            FlayerPreferencesStore.shared.value.setVodOptIn(.sourceExplanations, to: true)
            let ready = longSeries()
            // The search result before `ac=detail` answered: the offer has no play list yet.
            var waiting = ready
            waiting.title.offers = waiting.title.offers.map { offer in
                var offer = offer
                offer.lines = []
                offer.detailLoaded = false
                return offer
            }
            waiting.isLoadingDetail = true
            session.snapshotVodDetail = VodDetailFixture(data: waiting, poster: nil)
            session.ui.vodPlayback.episodeNumber = 0
            session.ui.vodPlayback.linePanelShowsReasons = true
            var userOffset: CGFloat = -1
            // The fixture is not observed: a change of something the panel's body reads makes it read the new data.
            @MainActor func deliver(_ data: VodDetailData, _ host: NSView) {
                session.snapshotVodDetail = VodDetailFixture(data: data, poster: nil)
                session.ui.inspectorVisible.toggle()
                settle(host)
            }
            @MainActor func settle(_ host: NSView) {
                for _ in 0..<3 {
                    host.layoutSubtreeIfNeeded()
                    host.window?.displayIfNeeded()
                    _ = RunLoop.main.run(mode: .default, before: .distantPast)
                }
            }
            try hosted(VodLinePanel(session: session), CGSize(width: 900, height: 420), afterFirstLayout: { host in
                // The panel has measured itself and acted on it while the lists are still on the way.
                settle(host)
                deliver(ready, host)
                // The viewer scrolls after the jump; a later change of the content leaves them there.
                guard let scroll = verticalScroll(in: host), let doc = scroll.documentView else { return }
                userOffset = doc.isFlipped ? doc.bounds.minY + 20 : doc.bounds.maxY - scroll.contentSize.height - 20
                scroll.contentView.scroll(to: NSPoint(x: 0, y: userOffset))
                scroll.reflectScrolledClipView(scroll.contentView)
                settle(host)
                deliver(ready, host)
            }) { host, _ in
                let scroll = try #require(verticalScroll(in: host))
                #expect(userOffset >= 0 && abs(scroll.contentView.bounds.origin.y - userOffset) < 1, "not moved again")
            }
            session.snapshotVodDetail = VodDetailFixture(data: waiting, poster: nil)
            session.ui.vodPlayback.episodeNumber = 0
            session.ui.vodPlayback.linePanelShowsReasons = true
            try hosted(VodLinePanel(session: session), CGSize(width: 900, height: 420), afterFirstLayout: { host in
                // The panel has measured itself and acted on it while the lists are still on the way.
                settle(host)
                deliver(ready, host)
            }) { _, frames in
                let viewport = try #require(frames["player.lines.viewport"])
                let reason = try #require(frames["player.lines.reasons"])
                let episodes = try #require(frames["vod.heading.episodes"], "the lists arrived")
                #expect(episodes.maxY < viewport.minY)
                #expect(reason.height > 0 && reason.minY >= viewport.minY - 1 && reason.minY < viewport.maxY - 1,
                        "heading \(reason), viewport \(viewport)")
            }
        }
    }

    @Test func scrollingWhilePlayListsLoadCancelsTheJumpToReasons() throws {
        // Pure rule checks
        let frame = VodLinePanel.ReasonsFrame(frame: CGRect(x: 0, y: 420, width: 400, height: 140), whileLoading: false)
        let extents = VodLinePanel.Extents(viewport: 300, content: 600, offset: 0)
        #expect(VodLinePanel.reasonsJumpOffset(opensReasons: true, positionedReasons: false, userScrolled: false,
                                               isLoading: false, measured: frame, extents: extents) == 300)
        #expect(VodLinePanel.reasonsJumpOffset(opensReasons: true, positionedReasons: false, userScrolled: true,
                                               isLoading: false, measured: frame, extents: extents) == nil)
        #expect(VodLinePanel.didUserScroll(phase: .interacting))
        #expect(VodLinePanel.didUserScroll(phase: .decelerating))
        #expect(!VodLinePanel.didUserScroll(phase: .idle))
        #expect(!VodLinePanel.didUserScroll(phase: .animating))
        #expect(!VodLinePanel.didUserScroll(offset: 0) && !VodLinePanel.didUserScroll(offset: 1))
        #expect(VodLinePanel.didUserScroll(offset: 12))

        // Mounted panel: user scrolls while waiting for play lists; delivering the lists does not jump to reasons.
        try withPlayingFixture { fixture in
            let session = fixture.session
            FlayerPreferencesStore.shared.value.vodEnabled = true
            FlayerPreferencesStore.shared.value.setVodOptIn(.sourceExplanations, to: true)
            let ready = longSeries()
            var waiting = ready
            waiting.title.offers = waiting.title.offers.map { offer in
                var offer = offer
                offer.lines = []
                offer.detailLoaded = false
                return offer
            }
            waiting.isLoadingDetail = true
            session.snapshotVodDetail = VodDetailFixture(data: waiting, poster: nil)
            session.ui.vodPlayback.episodeNumber = 0
            session.ui.vodPlayback.linePanelShowsReasons = true

            var scrolledOriginY: CGFloat = -1
            @MainActor func settle(_ host: NSView) {
                for _ in 0..<3 {
                    host.layoutSubtreeIfNeeded()
                    host.window?.displayIfNeeded()
                    _ = RunLoop.main.run(mode: .default, before: .distantPast)
                }
            }
            @MainActor func deliver(_ data: VodDetailData, _ host: NSView) {
                session.snapshotVodDetail = VodDetailFixture(data: data, poster: nil)
                session.ui.inspectorVisible.toggle()
                settle(host)
            }
            // Use a compact height (300) so the loading state itself is scrollable and can be scrolled before ready arrives.
            try hosted(VodLinePanel(session: session), CGSize(width: 900, height: 300), afterFirstLayout: { host in
                settle(host)
                guard let scroll = verticalScroll(in: host), let doc = scroll.documentView else { return }
                scrolledOriginY = doc.isFlipped ? doc.bounds.minY + 24 : doc.bounds.maxY - scroll.contentSize.height - 24
                scroll.contentView.scroll(to: NSPoint(x: 0, y: scrolledOriginY))
                scroll.reflectScrolledClipView(scroll.contentView)
                settle(host)
                deliver(ready, host)
            }) { host, frames in
                let scroll = try #require(verticalScroll(in: host))
                let viewport = try #require(frames["player.lines.viewport"])
                let reason = try #require(frames["player.lines.reasons"])
                try #require(scrolledOriginY >= 0, "loading state must be scrollable")
                #expect(reason.minY >= viewport.maxY - 1, "must not have jumped to reasons after user scrolled: reason=\(reason) viewport=\(viewport)")
                #expect(abs(scroll.contentView.bounds.origin.y - scrolledOriginY) < 2, "viewport should stay where the user scrolled")
            }
        }
    }

    private func verticalScroll(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView, let doc = scroll.documentView, doc.bounds.height > scroll.contentSize.height + 1 { return scroll }
        for child in view.subviews { if let scroll = verticalScroll(in: child) { return scroll } }
        return nil
    }

    /// The actual child value of SubtitleTab.body (do not walk the coordinator, state boxes or actions).
    private func actionGroups(in value: Any, depth: Int = 0) -> InspectorChipGroups? {
        if let groups = value as? InspectorChipGroups { return groups }
        let mirror = Mirror(reflecting: value)
        guard depth < 36, mirror.displayStyle != .class else { return nil }
        for child in mirror.children { if let result = actionGroups(in: child.value, depth: depth + 1) { return result } }
        return nil
    }

    @Test func subtitleTranslationUsesAnOrdinaryChipAndRetainsItsAvailabilityAndAction() throws {
        try withPlayingFixture { fixture in
            fixture.session.ui.inspectorTab = .subtitles
            try hosted(InspectorView(session: fixture.session), CGSize(width: 330, height: 740)) { _, frames in
                let realGroup = try #require(frames["player.subtitles.actions"])
                #expect(realGroup.width > 0 && realGroup.height > 0)
            }
            // Inspect the element actually inserted into the shipped group; using a different
            // prominent chip at the call site now fails even if the old computed property survives.
            let groups = try #require(actionGroups(in: SubtitleTab(session: fixture.session).body))
            let matches = (groups.first + groups.second).filter { $0.title == FL("翻译字幕") }
            #expect(matches.count == 1)
            let chip = try #require(matches.first)
            if case .secondary = chip.style {} else { Issue.record("translation must use the ordinary chip") }
            #expect(chip.symbol == "character.bubble" && chip.title == FL("翻译字幕"))
            let availability = fixture.session.controller.subtitleActionAvailability.translate
            #expect(chip.isEnabled == availability.isEnabled && chip.disabledReason == availability.reason)
            chip.action()
            #expect(fixture.session.ui.overlay == .translate)
        }
    }

    @Test func actualBarsAreFivePointsAndTheNinePointTargetProtrudesWithLowAndHighReadings() throws {
        for measured in [-32.0, -9.0] {
            let state = AudioEffectFixtureSource(device: AudioEffectFixtureSource.airPods, content: AudioEffectFixtureSource.film51)
            state.settings.mode = .smart
            state.measured = AudioMeasuredLoudness(shortTerm: measured, spread: 3)
            let reading = state.inspectorState.loudness
            #expect(reading.isVisible && !reading.isPaused)
            try hosted(AudioLoudnessReadout(readout: reading), CGSize(width: 330, height: 72)) { _, frames in
                let track = try #require(frames["player.loudness.track"])
                let fill = try #require(frames["player.loudness.fill"])
                let a = try #require(frames["player.loudness.tick.0"])
                let b = try #require(frames["player.loudness.tick.1"])
                #expect(abs(track.width - 58) < 0.01 && abs(track.height - 5) < 0.01 && abs(fill.height - 5) < 0.01)
                for tick in [a, b] {
                    #expect(abs(tick.height - 9) < 0.01)
                    #expect(abs(track.minY - tick.minY - 2) < 0.01 && abs(tick.maxY - track.maxY - 2) < 0.01)
                }
                #expect(a.minX < b.minX)
                if measured == -32 { #expect(fill.maxX < a.minX) } else { #expect(fill.maxX > b.minX) }
            }
        }
    }

    private func labelInk<V: View>(_ label: V) throws -> [UInt8] {
        try hosted(label, CGSize(width: 96, height: 32)) { host, _ in
            let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            return (0..<image.pixelsHigh).flatMap { y in
                (0..<image.pixelsWide).map { x in
                    let red = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)?.redComponent ?? 0
                    return UInt8(max(0, min(255, (255 * red).rounded())))
                }
            }
        }
    }

    @Test func bothRealInfoLayoutsUseSecondaryLabelInkAndGroupSizeForTheHeading() throws {
        try withPlayingFixture { fixture in
            for language in [FlayerL10n.Language.zhHans, .de] {
                try FlayerL10n.$override.withValue(language) {
                    let hud = PlaybackInfoHUD(session: fixture.session)
                    let label = FL("内核")
                    let actual = try labelInk(hud.rowLabel(label, column: 80))
                    @MainActor func reference(_ style: FlayerToken) throws -> [UInt8] {
                        try labelInk(Text(label).flayerFont(.caption).foregroundStyle(style)
                            .frame(width: 80, alignment: .leading).fixedSize(horizontal: false, vertical: true))
                    }
                    let secondary = try reference(FlayerPalette.textSecondary), tertiary = try reference(FlayerPalette.textTertiary)
                    #expect(actual == secondary && secondary != tertiary)
                    let expected = try hosted(Text(FL("播放信息")).flayerFont(.groupLabel).tracking(0.6)
                        .flayerLayoutProbe("heading"), CGSize(width: 180, height: 50)) { _, frames in try #require(frames["heading"]) }
                    try hosted(hud, CGSize(width: 540, height: 420)) { _, frames in
                        let heading = try #require(frames["player.hud.heading"])
                        #expect(abs(heading.height - expected.height) < 0.5 && abs(heading.width - expected.width) < 0.5)
                        #expect(frames["player.hud.label." + label] != nil, "the real row uses the tested label in this language")
                    }
                }
            }
        }
    }

    private func bitmap(_ host: NSView) throws -> NSBitmapImageRep {
        let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        return image
    }

    /// Return the lower-corner pixel and a neighbour on the same row after an actual native scroll.
    /// The ink belongs to the SwiftUI scroll document, not to a second AppKit rendering layer.
    private func cornerSamples<V: View>(_ view: V, _ size: CGSize, _ probe: String) throws -> [NSColor] {
        try hosted(view, size) { host, frames in
            let viewport = try #require(frames[probe])
            let scroll = try #require(verticalScroll(in: host)), doc = try #require(scroll.documentView)
            let delta = (doc.bounds.height - scroll.contentSize.height) / 2
            #expect(delta > 5)
            let origin = scroll.contentView.bounds.origin
            let y = doc.isFlipped ? doc.bounds.minY + delta : doc.bounds.maxY - scroll.contentSize.height - delta
            scroll.contentView.scroll(to: NSPoint(x: origin.x, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
            host.layoutSubtreeIfNeeded()
            host.window?.displayIfNeeded()
            _ = RunLoop.main.run(mode: .default, before: .distantPast)
            host.layoutSubtreeIfNeeded()
            #expect(abs(scroll.contentView.bounds.origin.y - origin.y) > 1)
            let rep = try bitmap(host)
            func sample(_ x: CGFloat) -> NSColor {
                let ix = min(max(0, Int(x * CGFloat(rep.pixelsWide) / size.width)), rep.pixelsWide - 1)
                let iy = min(max(0, Int((viewport.maxY - 2) * CGFloat(rep.pixelsHigh) / size.height)), rep.pixelsHigh - 1)
                return rep.colorAt(x: ix, y: iy)?.usingColorSpace(.sRGB) ?? .black
            }
            return [sample(viewport.minX + 2), sample(viewport.minX + 30), sample(viewport.midX)]
        }
    }

    @Test func theRealScrolledLineDocumentDoesNotPaintItsLowerCorner() throws {
        try withPlayingFixture { fixture in
            @MainActor func compare<V: View>(_ size: CGSize, _ probe: String, _ view: (Color?) -> V) throws {
                let base = try cornerSamples(view(nil), size, probe)
                let ink = try cornerSamples(view(Color(.sRGB, red: 1, green: 0, blue: 1)), size, probe)
                func difference(_ a: NSColor, _ b: NSColor) -> CGFloat {
                    max(abs(a.redComponent - b.redComponent),
                        abs(a.greenComponent - b.greenComponent), abs(a.blueComponent - b.blueComponent))
                }
                // Color-managed cached windows lift green even in a valid magenta stimulus. Calibrate against
                // the same document's independently sampled middle pixel, not raw device (1, 0, 1).
                let positive = ink[1], reference = ink[2]
                #expect(positive.redComponent > positive.greenComponent + 0.5 && positive.blueComponent > positive.greenComponent + 0.5
                        && positive.redComponent > base[1].redComponent + 0.5 && positive.blueComponent > base[1].blueComponent + 0.5
                        && difference(positive, reference) <= 0.02,
                        "the positive control must change strongly to the same painted magenta as mid-viewport at \(probe): \(base[1]) -> \(positive), reference \(reference)")
                #expect(difference(base[0], ink[0]) < 0.08 && difference(ink[0], reference) > 0.5,
                        "all background channels must remain unchanged beyond the bottom curve at \(probe): \(base[0]) -> \(ink[0])")
            }
            fixture.session.snapshotVodDetail = VodDetailFixture(data: longSeries(), poster: nil)
            try compare(CGSize(width: 900, height: 420), "player.lines.viewport") {
                VodLinePanel(session: fixture.session, documentProbeInk: $0)
            }
        }
    }

    /// Read the actual rendered letters at a header location; the probe is only its bounding
    /// rectangle. A profile counts light glyph pixels by column, subtracting the form's ground.
    private func headerInk(_ host: NSView, _ frame: CGRect) throws -> [Int] {
        let rep = try bitmap(host)
        let sx = CGFloat(rep.pixelsWide) / host.bounds.width, sy = CGFloat(rep.pixelsHigh) / host.bounds.height
        let xs = max(0, Int(floor(frame.minX * sx)))..<min(rep.pixelsWide, Int(ceil(frame.maxX * sx)))
        let ys = max(0, Int(floor(frame.minY * sy)))..<min(rep.pixelsHigh, Int(ceil(frame.maxY * sy)))
        let sample: [[CGFloat]] = xs.map { x in ys.map { y in rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)?.redComponent ?? 0 } }
        let shades = sample.flatMap { $0 }
        let low = try #require(shades.min()), high = try #require(shades.max())
        #expect(high > low + 0.1, "the header must contain visible letters")
        let cut = (low + high) / 2
        var profile = sample.map { $0.filter { $0 > cut }.count }
        while profile.first == 0 { profile.removeFirst() }
        while profile.last == 0 { profile.removeLast() }
        return profile
    }

    private func inkDistance(_ lhs: [Int], _ rhs: [Int]) -> Int {
        (0..<max(lhs.count, rhs.count)).reduce(0) { total, index in
            total + abs((index < lhs.count ? lhs[index] : 0) - (index < rhs.count ? rhs[index] : 0))
        }
    }

    @Test func theEpisodePatternFormActuallyLabelsItsSeriesGroupInEachLanguage() throws {
        for (language, expected) in [(FlayerL10n.Language.de, "Serie"), (.fr, "Série"), (.en, "Series")] {
            try FlayerL10n.$override.withValue(language) {
                let view = EpisodePatternsView(data: EpisodePatternsFixture.data())
                let size = CGSize(width: 720, height: 900)
                @MainActor func reference(_ label: String) throws -> [Int] {
                    let form = UtilityPanelPage(title: FL("检测片头片尾")) {
                        Section { Text(verbatim: "A") } header: { Text(verbatim: label).flayerLayoutProbe("test.header") }
                    }
                    return try hosted(form, size) { host, frames in
                        let header = try #require(frames["test.header"])
                        return try headerInk(host, header)
                    }
                }
                let wanted = try reference(expected), episode = try reference(FL("剧集"))
                try hosted(view, size) { host, frames in
                    let heading = try #require(frames["player.episodePatterns.heading." + expected])
                    #expect(heading.height > 0)
                    let actual = try headerInk(host, heading)
                    #expect(!actual.isEmpty && wanted != episode && inkDistance(actual, wanted) < inkDistance(actual, episode),
                            "painted series glyphs in \(language), not just a correctly named probe")
                    #expect(frames["player.episodePatterns.heading." + FL("剧集")] == nil)
                }
            }
        }
    }
}
