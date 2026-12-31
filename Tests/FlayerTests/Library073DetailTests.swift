import AppKit
import SwiftUI
import Testing
@testable import Flayer

@Suite("0.8 library and drive detail", .serialized)
@MainActor
struct Library073DetailTests {
    @Test func heroKeeps520PointsAndAllFourScrimStopsContinuous() {
        #expect(TitleDetailLayout.textColumnEnd(compact: false, cardWidth: 1008) == 758)
        #expect(FlayerMetrics.detailTextMaxWidth == 640) // Non-hero text columns did not shrink.
        let samples: [(width: CGFloat, room: CGFloat, far: Double, right: Double)] = [
            (200, 0, 0.66, 0.66), (818, 60, 0.48, 0.48), (878, 120, 0.30, 0.30),
            (938, 180, 0.30, 0.375), (998, 240, 0.30, 0.45), (1158, 400, 0.30, 0.45),
        ]
        for (width, room, far, right) in samples {
            let end = TitleDetailLayout.textColumnEnd(compact: false, cardWidth: width)
            #expect(width - end == room)
            let stops = TitleDetailLayout.scrimStops(compact: false, cardWidth: width)
            #expect(stops.map(\.location) == [0, Double(end / width), Double(min(end + 120, width) / width), 1])
            #expect(stops[0].opacity == 0.78 && stops[1].opacity == 0.66)
            #expect(abs(stops[2].opacity - far) < 1e-9 && abs(stops[3].opacity - right) < 1e-9)
        }
        let left = TitleDetailLayout.scrimStops(compact: false, cardWidth: 878 - 0.001)
        let right = TitleDetailLayout.scrimStops(compact: false, cardWidth: 878 + 0.001)
        #expect(abs(left[3].opacity - right[3].opacity) < 0.00001)
        let zero = TitleDetailLayout.scrimStops(compact: true, cardWidth: 0)
        #expect(zero.map(\.location) == [0, 1, 1, 1])
    }

    @Test func wideHeroButtonsWrapAt520InsteadOfClipping() {
        func height(_ width: CGFloat) -> CGFloat {
            let row = DriveHeroButtons {
                Color.clear.frame(width: 200, height: 30)
            } second: {
                Color.clear.frame(width: 190, height: 30)
            } third: {
                Color.clear.frame(width: 145, height: 30)
            }
            let host = NSHostingView(rootView: row.frame(width: width).fixedSize(horizontal: false, vertical: true)
                .flayerTextScaleRoot().flayerHostedRoot())
            return host.fittingSize.height
        }
        #expect(height(640) == 30)
        #expect(height(FlayerMetrics.detailHeroTextMaxWidth) == 60 + FlayerSpace.sm)
    }

    @Test func firstScrolledPointGroundsBarBeforeStickyPlay() {
        let below = HomeLayout.isScrolled(contentOffsetY: -9, topInset: 10)
        let above = HomeLayout.isScrolled(contentOffsetY: -8.99, topInset: 10)
        let buttonsInView = TitleDetailLayout.showsStickyPlay(buttonsBottom: FlayerMetrics.homeTopRowHeight + 12)
        let buttonsGone = TitleDetailLayout.showsStickyPlay(buttonsBottom: FlayerMetrics.homeTopRowHeight - 1)
        #expect(!below && above && !buttonsInView && buttonsGone)
        #expect(!TitleDetailLayout.groundsTopBar(scrolled: below, sticky: buttonsInView, fixtureScrolled: false))
        #expect(TitleDetailLayout.groundsTopBar(scrolled: above, sticky: buttonsInView, fixtureScrolled: false))
        #expect(TitleDetailLayout.groundsTopBar(scrolled: false, sticky: buttonsGone, fixtureScrolled: false))
        #expect(TitleDetailLayout.groundsTopBar(scrolled: false, sticky: false, fixtureScrolled: true))
    }

    private func file(_ id: Int64, watched: Bool = false) -> TitleDetailFile {
        TitleDetailFile(id: id, url: URL(string: "https://drive.invalid/S01/E\(id).mkv")!,
                        title: "时轨之门", season: 1, episode: Int(id), duration: 1800, watched: watched)
    }

    @Test func openedSingletonHasNoMarkAndWatchedStillKeepsSpokenStatus() throws {
        let clicked = file(1, watched: true), other = file(2)
        for files in [[clicked], [clicked, other]] {
            let local = TitleDetailLocal(titleKey: "local", displayTitle: "时轨之门", kind: .series, files: files,
                                         pinnedFileID: clicked.id, isDrive: true)
            let group = try #require(local.seasons.first)
            let rows = TitleDetailEpisodes.rows(group: group, local: local, season: nil, tmdbReady: false,
                                                missing: [], drives: RemoteDriveRegistry())
            let row = try #require(rows.first(where: { $0.id == clicked.id }))
            #expect(local.playbackFile?.id == clicked.id && row.isPinned)
            #expect(TitleDetailLayout.marksOpenedFile(isPinned: row.isPinned, fileCount: local.files.count) == (files.count > 1))
            #expect(!TitleDetailLayout.marksOpenedFile(isPinned: false, fileCount: local.files.count))
            #expect(row.status == .watched && row.accessibilityValue.contains(FL("已看完")))
            #expect(row.status.visualLabel(checkOnStill: true) == nil)
            #expect(row.status.visualLabel(checkOnStill: false) == FL("已看完"))
        }
        #expect(TitleDetailEpisodes.Status.remaining("12:00").visualLabel(checkOnStill: true) == "12:00")
    }

    @Test func singleGroupHeaderLeavesCountToTheSummary() throws {
        let files = [file(1), file(2)]
        let local = TitleDetailLocal(titleKey: "single", displayTitle: "时轨之门", kind: .series, files: files)
        #expect(TitleDetailEpisodes.options(local).isEmpty)
        let group = try #require(local.seasons.first)
        let header = TitleDetailSections.episodeHeader(isFilms: false)
        #expect(header.title == FL("剧集", context: "episodes") && header.count == nil)
        let summary = TitleDetailEpisodes.summary(group: group, local: local, tmdbSeason: nil, showsSeasonName: false)
        #expect(summary.contains(TitleDetailFormat.count(2)))
        #expect(TitleDetailSections.episodeHeader(isFilms: true).count == nil)
    }

    private struct EdgeProbe: NSViewRepresentable {
        let marker: NSView
        func makeNSView(context: Context) -> NSView { marker }
        func updateNSView(_ nsView: NSView, context: Context) {}
    }

    @Test func inlineStatusButtonsAndShortTextShareTheArtMidline() {
        for artHeight in [CGFloat(63), 90] {
            let text = NSView(), status = NSView(), button = NSView()
            let root = HStack(alignment: .top, spacing: 8) {
                EdgeProbe(marker: text).frame(width: 72, height: 14)
                    .modifier(TitleDetailRowTextColumn(hasOverview: false, artHeight: artHeight))
                TitleDetailInlineStatus(width: 132, artHeight: artHeight) {
                    EdgeProbe(marker: status).frame(width: 40, height: 14)
                    EdgeProbe(marker: button).frame(width: 28, height: 28)
                }
            }.frame(width: 320, height: artHeight).flayerTextScaleRoot().flayerHostedRoot()
            let host = NSHostingView(rootView: root)
            host.frame = CGRect(x: 0, y: 0, width: 320, height: artHeight)
            host.layoutSubtreeIfNeeded()
            for marker in [text, status, button] {
                #expect(marker.isDescendant(of: host))
                #expect(abs(marker.convert(marker.bounds, to: host).midY - artHeight / 2) <= 0.5)
            }
            #expect(status.convert(status.bounds, to: host).maxX <= button.convert(button.bounds, to: host).minX)
        }
    }

    @Test func rowOutsetAlignsTheStillWithoutClippingDriveOverlay() {
        let marker = NSView()
        let width: CGFloat = 560
        let root = EdgeProbe(marker: marker)
            .modifier(TitleDetailListOutset())
            .padding(.horizontal, FlayerSpace.lg) // The overlay's smaller margin, not the full-page margin.
            .frame(width: width, height: 100).flayerTextScaleRoot().flayerHostedRoot()
        let host = NSHostingView(rootView: root)
        host.frame = CGRect(x: 0, y: 0, width: width, height: 100)
        host.layoutSubtreeIfNeeded()
        #expect(marker.isDescendant(of: host))
        let rect = marker.convert(marker.bounds, to: host)
        #expect(rect.minX == FlayerSpace.lg - 12 && rect.maxX == width - FlayerSpace.lg + 12)
        #expect(rect.minX > 0 && rect.maxX < width)
        #expect(rect.minX + FlayerMetrics.detailEpisodeRowPadding == FlayerSpace.lg)
    }

    @Test func castArrowsAreReachableBeforeHoverAndHaveNoDeadEnd() throws {
        #expect(TitleDetailLayout.castLeadingInset(itemWidth: 88) == 8)
        #expect(TitleDetailLayout.castLeadingInset(itemWidth: 112) == 20)
        func state(_ offset: CGFloat, hover: Bool = false, focus: Bool = false, count: Int = 8) -> TitleDetailCastRow.Paging {
            TitleDetailCastRow.paging(geometry: .init(offset: offset, content: 788, available: 296),
                                      available: 288, count: count, itemWidth: 88, hovering: hover, arrowFocused: focus)
        }
        let rest = state(0), hovered = state(0, hover: true), middle = state(230, focus: true), end = state(492, focus: true)
        #expect(!rest.painted.back && !rest.painted.forward && !rest.reachable.back && rest.reachable.forward)
        #expect(!hovered.painted.back && hovered.painted.forward)
        #expect(middle.painted.back && middle.painted.forward && middle.reachable == middle.painted)
        #expect(end.painted.back && !end.painted.forward && !end.reachable.forward)
        let short = state(0, hover: true, focus: true, count: 2)
        #expect(!short.reachable.back && !short.reachable.forward && short.reachable == short.painted)

        let size = CGSize(width: 316, height: 160)
        let cast = castItems(count: 8)
        for (margin, scale) in [(FlayerSpace.lg, FlayerTextSize.largest.scale), (FlayerMetrics.homeMargin, 1)] {
            let width = FlayerMetrics.widened(FlayerMetrics.detailCastItemWidth, scale: scale)
            let idealOutset = TitleDetailLayout.castLeadingInset(itemWidth: width)
            let outset = TitleDetailLayout.castLeadingOutset(itemWidth: width, horizontalMargin: margin)
            let firstPortraitX = margin - outset + idealOutset
            let row = TitleDetailCastRow(items: cast, images: .init(), available: size.width - 2 * margin, horizontalMargin: margin)
                .padding(.horizontal, margin)
            try mounted(row, size: size, textScale: scale) { _, layout in
                let avatar = try #require(layout.frames["detail.cast.portrait.0"])
                #expect(abs(avatar.minX - firstPortraitX) <= 0.7)
                #expect(avatar.width == FlayerMetrics.detailCastAvatar)
                #expect(layout.frames["detail.cast.arrow.back.disabled"] != nil)
                #expect(layout.frames["detail.cast.arrow.forward.enabled"] != nil)
            }
        }
    }

    private func castItems(count: Int) -> [TitleDetailCast.Item] {
        let names = ["时轨之门", "星环战记", "晴空物语", "雾港的回声"]
        var details = TMDBTitleDetails()
        details.cast = (0..<count).map { TMDBCastMember(id: $0 + 1, name: names[$0 % names.count], character: nil, profile: nil) }
        return TitleDetailCast.items(details)
    }

    @Test(arguments: [FlayerL10n.Language.de, .fr])
    func distinguishesEpisodesFromSeriesInTheActualHeaderAndSearch(_ language: FlayerL10n.Language) {
        FlayerL10n.$override.withValue(language) {
            let expected = language == .de ? ("Folgen", "Serie", "Filme") : ("Épisodes", "Série", "Films")
            #expect(TitleDetailSections.episodeHeader(isFilms: false).title == expected.0)
            #expect(MediaSearchRules.cinemaCategoryLabel(.series) == expected.1)
            #expect(TitleDetailSections.episodeHeader(isFilms: true).title == expected.2)
        }
    }

    @Test(arguments: [FlayerL10n.Language.fr, .ru, .en, .de, .es, .ptBR])
    func castCaptionIsBareButSpokenRoleIsExplicit(_ language: FlayerL10n.Language) throws {
        try FlayerL10n.$override.withValue(language) {
            let person = "晴空物语", character = "雾港的回声"
            var details = TMDBTitleDetails()
            details.cast = [TMDBCastMember(id: 1, name: person, character: " \(character) ", profile: nil),
                            TMDBCastMember(id: 2, name: "星环战记", character: " ", profile: nil)]
            let items = TitleDetailCast.items(details)
            let withRole = try #require(items.first)
            let noRole = try #require(items.last)
            #expect(withRole.name == person && withRole.role == character)
            let expected: String
            switch language {
            case .fr: expected = "dans le rôle de \(character)"
            case .ru: expected = "в роли \(character)"
            case .en: expected = "as \(character)"
            case .de: expected = "als \(character)"
            default: expected = "como \(character)"
            }
            #expect(withRole.accessibilityRoleText == expected)
            #expect(noRole.role == nil && noRole.accessibilityRoleText.isEmpty)
        }
    }

    @Test func castChangesFocusOnlyWhenTheScrollRemovesItsDirection() throws {
        typealias Arrow = TitleDetailCastRow.Direction
        func reachable(_ offset: CGFloat, count: Int = 8) -> FlayerShelfRules.Arrows {
            TitleDetailCastRow.paging(geometry: .init(offset: offset, content: 788, available: 296),
                                      available: 288, count: count, itemWidth: 88, hovering: false, arrowFocused: true).reachable
        }
        #expect(TitleDetailCastRow.focusAfterScrolling(Arrow.forward, reachable: reachable(492)) == .back)
        #expect(TitleDetailCastRow.focusAfterScrolling(Arrow.back, reachable: reachable(0)) == .forward)
        #expect(TitleDetailCastRow.focusAfterScrolling(Arrow.forward, reachable: reachable(230)) == .forward)
        #expect(TitleDetailCastRow.focusAfterScrolling(Arrow.back, reachable: reachable(230)) == .back)
        #expect(TitleDetailCastRow.focusAfterScrolling(Arrow.forward, reachable: reachable(0, count: 2)) == nil)

        let size = CGSize(width: 296, height: 155)
        // Inject a focus-state endpoint only. The real row owns the geometry callback, the two native buttons'
        // enabled state, and the handoff. The test does not claim a system Tab or a VoiceOver action.
        var current: Arrow?
        var changed: [Arrow?] = []
        let row = TitleDetailCastRow(items: castItems(count: 8), images: .init(), available: size.width, horizontalMargin: 0)
            .environment(\.titleDetailCastFocus, Binding(get: { current }, set: { current = $0; changed.append($0) }))
        try mounted(row, size: size) { host, layout in
            let scroll = try #require(horizontalScroll(in: host))
            let document = try #require(scroll.documentView)
            let end = document.bounds.maxX - scroll.contentSize.width
            #expect(end > 250)
            #expect(layout.frames["detail.cast.arrow.back.disabled"] != nil)
            #expect(layout.frames["detail.cast.arrow.forward.enabled"] != nil)

            @MainActor func jump(_ x: CGFloat) {
                scroll.contentView.scroll(to: CGPoint(x: x, y: scroll.contentView.bounds.origin.y))
                scroll.reflectScrolledClipView(scroll.contentView)
                settle(host)
                #expect(abs(scroll.contentView.bounds.minX - x) <= 1)
            }

            current = .forward
            jump(end)
            #expect(current == .back && changed == [Arrow.back])
            #expect(layout.frames["detail.cast.arrow.back.enabled"] != nil)
            #expect(layout.frames["detail.cast.arrow.forward.disabled"] != nil)

            jump(0)
            #expect(current == .forward && changed == [Arrow.back, .forward])
            jump(end / 2)
            #expect(current == .forward && changed == [Arrow.back, .forward])
        }
    }

    private func horizontalScroll(in node: NSView) -> NSScrollView? {
        if let scroll = node as? NSScrollView, (scroll.documentView?.frame.width ?? 0) > scroll.contentSize.width + 50 { return scroll }
        return node.subviews.lazy.compactMap { horizontalScroll(in: $0) }.first
    }

    // Mount the real layout offscreen. The window is never ordered and the session never opens a source or connects.
    private final class MountedLayout {
        var frames: [String: CGRect] = [:]
    }

    private func settle(_ host: NSView) {
        // AppKit layout, then the next pending SwiftUI geometry transaction; no elapsed-time assumption.
        host.layoutSubtreeIfNeeded()
        host.window?.displayIfNeeded()
        _ = RunLoop.main.run(mode: .default, before: .distantPast)
        host.layoutSubtreeIfNeeded()
        host.window?.displayIfNeeded()
    }

    private func mounted<V: View>(
        _ view: V, size: CGSize, scheme: ColorScheme = .light, background: Color = .white, textScale: CGFloat = 1,
        check: (NSView, MountedLayout) throws -> Void
    ) rethrows {
        _ = NSApplication.shared
        let layout = MountedLayout()
        let root = view.frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(background)
            .coordinateSpace(name: "flayerLayoutProbe")
            .environment(\.flayerLayoutProbe) { layout.frames[$0] = $1 }
            .environment(\.colorScheme, scheme)
            .environment(\.flayerTextScale, textScale)
            .environment(\.flayerHoverOverride, false)
            .environment(\.flayerAccessibility, .init(reduceMotion: true, reduceTransparency: true, increaseContrast: false))
            .environment(\.flayerSnapshot, FlayerSnapshotContext())
        let host = NSHostingView(rootView: root)
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        settle(host)
        try check(host, layout)
    }

    private func offscreenSession(in folder: URL) -> FlayerSession {
        let player = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                         playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
                                         library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        return FlayerSession(controller: player)
    }

    private func driveFixture(_ local: TitleDetailLocal, session: FlayerSession) throws -> (NASBrowserState, DriveDetailLevel) {
        let state = NASBrowserState(environment: NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: session.controller.playlist, open: { _ in },
            openItem: { _, _ in }, loadSubtitle: { _ in },
            makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "fixture") },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [] }))
        let file = try #require(local.files.first)
        let entry = NetworkShareEntry(url: file.url, name: file.url.lastPathComponent, kind: .media, size: nil, modified: nil)
        let output = DriveTitleDetailSource.Output(local: local, driveName: "Drive", folderTitle: "时轨之门",
                                                   sizes: [:], entries: [file.id: entry], sidecars: [], query: nil, season: 1,
                                                   posterSeed: "fixture", posterTitle: local.displayTitle)
        let level = DriveDetailLevel(entry: entry, binding: DriveDetailBinding(output: output, historyOn: { false }))
        state.snapshotDetailFixture = TitleDetailFixture(local: local, drives: RemoteDriveRegistry())
        return (state, level)
    }

    private func screenshot(_ host: NSView) throws -> CGImage {
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        return try #require(rep.cgImage)
    }

    private func rgb(_ image: CGImage, in size: CGSize, x: CGFloat, y: CGFloat) throws -> [CGFloat] {
        let pixel = CGRect(x: floor(x * CGFloat(image.width) / size.width),
                           y: floor(y * CGFloat(image.height) / size.height), width: 1, height: 1)
        let crop = try #require(image.cropping(to: pixel))
        let color = try #require(NSBitmapImageRep(cgImage: crop).colorAt(x: 0, y: 0)?.usingColorSpace(.sRGB))
        return [color.redComponent, color.greenComponent, color.blueComponent]
    }

    private func colorDistance(_ a: [CGFloat], _ b: [CGFloat]) -> CGFloat {
        zip(a, b).map { abs($0.0 - $0.1) }.max() ?? 0
    }

    @Test func hostedDriveSectionsKeepTheirStillAlignedAndTheOpenedRowFilledNotOutlined() throws {
        let folder = try ArtworkTestSupport.scratchFolder("073-detail-rows")
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = offscreenSession(in: folder)
        let size = CGSize(width: 900, height: 410)
        let inner = size.width - 2 * FlayerSpace.lg
        let watched = file(1, watched: true)
        let pending = TitleDetailFile(id: 2, url: file(2).url, title: "星环战记", season: 1, episode: 2,
                                      duration: 1800, resumePosition: 720)
        let local = TitleDetailLocal(titleKey: "fixture", displayTitle: "时轨之门", kind: .series,
                                     files: [watched, pending, file(3)], pinnedFileID: watched.id, isDrive: true)
        let (state, level) = try driveFixture(local, session: session)
        let model = TitleDetailModel(drive: level.binding, fixture: state.snapshotDetailFixture)
        let body = VStack(alignment: .leading, spacing: 0) {
            Color.clear.frame(height: 1).frame(maxWidth: .infinity).flayerLayoutProbe("fixture.heroEdge")
            TitleDetailSections(model: model, session: session, innerWidth: inner, compact: false, isOverlay: true)
        }.padding(.horizontal, FlayerSpace.lg)
        try mounted(body, size: size) { host, layout in
            let frames = layout.frames
            let edge = try #require(frames["fixture.heroEdge"])
            let opened = try #require(frames["detail.episode.1.bounds"])
            let other = try #require(frames["detail.episode.3.bounds"])
            let still = try #require(frames["detail.episode.1.art"])
            let cue = try #require(frames["detail.episode.1.openedDot"])
            #expect(abs(still.minX - edge.minX) <= 0.5)
            #expect(opened.minX > 0 && opened.maxX < size.width)
            #expect(abs(opened.minX + FlayerMetrics.detailEpisodeRowPadding - still.minX) <= 0.5)
            #expect(abs(opened.maxX - edge.maxX - FlayerMetrics.detailEpisodeRowPadding) <= 0.5)
            #expect(cue.width == FlayerMetrics.detailNextUpMarker && cue.height == FlayerMetrics.detailNextUpMarker)
            #expect(frames["detail.episode.3.openedDot"] == nil)
            #expect(frames["detail.episode.1.status"] == nil, "Watched is already marked on the still")
            let runningArt = try #require(frames["detail.episode.2.art"])
            let text = try #require(frames["detail.episode.2.text"])
            let status = try #require(frames["detail.episode.2.status"])
            let play = try #require(frames["detail.episode.2.play"])
            for frame in [text, status, play] {
                #expect(abs(frame.midY - runningArt.midY) <= 1)
            }
            #expect(status.maxX <= play.minX)

            // A flat point of the upper edge is inside a former 2pt focus outline, but not near text or art.
            let picture = try screenshot(host)
            let rim = try rgb(picture, in: size, x: opened.midX, y: opened.minY + 1)
            let interior = try rgb(picture, in: size, x: opened.midX, y: opened.minY + 6)
            let unselected = try rgb(picture, in: size, x: other.midX, y: other.minY + 6)
            #expect(colorDistance(rim, interior) < 0.03, "No permanent colored outline on an unfocused opened row")
            #expect(colorDistance(interior, unselected) > 0.04, "The opened row still has a selected plate")
        }
    }

    @Test func hostedFilmListUsesTheSameMidlineAndStillOutsetAsTheEpisodeList() throws {
        let folder = try ArtworkTestSupport.scratchFolder("073-detail-films")
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = offscreenSession(in: folder)
        let size = CGSize(width: 900, height: 410)
        let watched = file(1, watched: true)
        let pending = TitleDetailFile(id: 2, url: file(2).url, title: "星环战记", duration: 1800, resumePosition: 720)
        // A named, locked match with no fetched description exercises the two-line text block without a network read.
        let finished = TitleDetailMemberFilm(id: "watched", file: watched, lockedTMDBTVSeriesID: "1", matchedTitle: "时轨之门",
                                             unitFolderName: "时轨之门")
        let resuming = TitleDetailMemberFilm(id: "resuming", file: pending, lockedTMDBTVSeriesID: "2", matchedTitle: pending.title,
                                             unitFolderName: pending.title)
        let local = TitleDetailLocal(titleKey: "fixture-films", displayTitle: "星环战记", kind: .series,
                                     files: [watched, pending], pinnedFileID: watched.id, isDrive: true,
                                     films: [finished, resuming])
        let (state, level) = try driveFixture(local, session: session)
        var fixture = try #require(state.snapshotDetailFixture)
        fixture.selectedSeason = .films
        fixture.selectedFilmKey = finished.id
        let detail = TitleDetailModel(drive: level.binding, fixture: fixture)
        let sections = VStack(alignment: .leading, spacing: 0) {
            Color.clear.frame(height: 1).frame(maxWidth: .infinity).flayerLayoutProbe("fixture.heroEdge")
            TitleDetailSections(model: detail, session: session, innerWidth: size.width - 2 * FlayerSpace.lg,
                                compact: false, isOverlay: true)
        }.padding(.horizontal, FlayerSpace.lg)
        try mounted(sections, size: size) { _, layout in
            let frames = layout.frames
            let edge = try #require(frames["fixture.heroEdge"])
            let watchedArt = try #require(frames["detail.film.1.art"])
            let activeBounds = try #require(frames["detail.film.1.bounds"])
            let resumingArt = try #require(frames["detail.film.2.art"])
            let text = try #require(frames["detail.film.2.text"])
            let status = try #require(frames["detail.film.2.status"])
            let play = try #require(frames["detail.film.2.play"])
            #expect(frames["detail.film.1.status"] == nil)
            #expect(abs(watchedArt.minX - edge.minX) <= 0.5 && abs(resumingArt.minX - edge.minX) <= 0.5)
            #expect(activeBounds.minX > 0 && activeBounds.maxX < size.width)
            for frame in [text, status, play] {
                #expect(abs(frame.midY - resumingArt.midY) <= 1)
            }
            #expect(status.maxX <= play.minX)
        }
    }

    private func verticalScroll(in node: NSView) -> NSScrollView? {
        if let scroll = node as? NSScrollView, (scroll.documentView?.frame.height ?? 0) > scroll.contentSize.height + 100 { return scroll }
        return node.subviews.lazy.compactMap { verticalScroll(in: $0) }.first
    }

    private func setScroll(_ offset: CGFloat, on scroll: NSScrollView, in host: NSView) throws {
        let document = try #require(scroll.documentView)
        let top = document.isFlipped ? document.bounds.minY : document.bounds.maxY - scroll.contentSize.height
        scroll.contentView.scroll(to: CGPoint(x: 0, y: document.isFlipped ? top + offset : top - offset))
        scroll.reflectScrolledClipView(scroll.contentView)
        settle(host)
    }

    private func expectActualBarScroll<V: View>(_ content: V, size: CGSize) throws {
        try mounted(content, size: size) { host, layout in
            let scroll = try #require(verticalScroll(in: host))
            try setScroll(0, on: scroll, in: host)
            #expect(layout.frames["home.top.ground"] == nil && layout.frames["home.top.play"] == nil)
            let start = scroll.contentView.bounds.origin.y
            try setScroll(4, on: scroll, in: host)
            #expect(abs(scroll.contentView.bounds.origin.y - start) >= 3)
            let ground = try #require(layout.frames["home.top.ground"])
            #expect(ground.width > 0 && ground.height > 0)
            #expect(layout.frames["home.top.play"] == nil, "The hero's buttons are still on screen")
            let document = try #require(scroll.documentView)
            try setScroll(min(800, document.bounds.height - scroll.contentSize.height), on: scroll, in: host)
            let play = try #require(layout.frames["home.top.play"])
            #expect(play.width > 0 && play.height > 0)
        }
    }

    @Test func actualLibraryAndDrivePageScrollGroundsTopBarBeforeStickyPlay() throws {
        let folder = try ArtworkTestSupport.scratchFolder("073-detail-scroll")
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = offscreenSession(in: folder)
        let size = CGSize(width: 900, height: 480)
        let layout = HomeLayout.frame(windowWidth: size.width, sidebarHidden: true)
        let files = (1...24).map { file(Int64($0)) }
        let title = HomeFixtures.title("时轨之门.mkv")
        let local = TitleDetailLocal(titleKey: title.key, displayTitle: title.displayTitle, kind: .series, files: files)
        let fixture = TitleDetailFixture(local: local, drives: RemoteDriveRegistry())
        try expectActualBarScroll(TitleDetailScreen(session: session, title: title, layout: layout, height: size.height,
                                                   fixture: fixture, selectPage: { _ in }), size: size)

        let remote = TitleDetailLocal(titleKey: "fixture-drive", displayTitle: title.displayTitle, kind: .series, files: files,
                                      pinnedFileID: 1, isDrive: true)
        let (state, level) = try driveFixture(remote, session: session)
        let home = DriveHomeChrome(layout: layout, page: .drives, selectPage: { _ in })
        try expectActualBarScroll(DriveDetailScreen(session: session, state: state, level: level, host: .page, home: home, size: size), size: size)
    }

    @Test func scrolledNativeDriveOverlayGroundKeepsBothPanelCornersClear() throws {
        let folder = try ArtworkTestSupport.scratchFolder("073-drive-overlay-corners")
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = offscreenSession(in: folder)
        let size = CGSize(width: 850, height: 470)
        let local = TitleDetailLocal(titleKey: "fixture-drive", displayTitle: "时轨之门", kind: .series,
                                     files: (1...24).map { file(Int64($0)) }, pinnedFileID: 1, isDrive: true)
        for scheme in [ColorScheme.light, .dark] {
            let (state, level) = try driveFixture(local, session: session)
            // Isolate paint from the moving scroll state: the full panel casts an alpha-dependent shadow onto these
            // same corner pixels. The real overlay bar still draws on a fixed opaque ground, with identical probes.
            let view = DriveDetailScreen(session: session, state: state, level: level, host: .overlay, home: nil, size: size)
                .environment(\.flayerFamily, .onVideo)
            try mounted(view, size: size, scheme: scheme, background: Color(red: 0.26, green: 0.55, blue: 0.31)) { host, layout in
                let scroll = try #require(verticalScroll(in: host))
                try setScroll(0, on: scroll, in: host)
                #expect(layout.frames["drive.detail.top.ground"] == nil)
                let before = try screenshot(host)
                try setScroll(4, on: scroll, in: host)
                let ground = try #require(layout.frames["drive.detail.top.ground"])
                #expect(layout.frames["drive.detail.top.play"] == nil)
                let after = try screenshot(host)
                let y = ground.minY + 1
                for x in [ground.minX + 1, ground.maxX - 2] {
                    let exposed = try rgb(before, in: size, x: x, y: y)
                    let scrolled = try rgb(after, in: size, x: x, y: y)
                    #expect(colorDistance(exposed, scrolled) < 0.03, "Rounded corner must still reveal the material underneath")
                }
                let barBefore = try rgb(before, in: size, x: ground.midX, y: y)
                let barAfter = try rgb(after, in: size, x: ground.midX, y: y)
                #expect(colorDistance(barBefore, barAfter) > 0.015, "A real center scrim was drawn, so the corner comparison is not vacuous")
            }
        }
    }

    @Test func pinnedDriveEpisodeHeadingCoversTheStillAndKeepsItsGroundOutOfTheRestingPanel() throws {
        let folder = try ArtworkTestSupport.scratchFolder("073-pinned-drive-heading")
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = offscreenSession(in: folder)
        let size = CGSize(width: 850, height: 550)
        let art = NSImage(size: NSSize(width: 160, height: 90), flipped: false) { rect in
            NSColor(srgbRed: 0.95, green: 0.1, blue: 0.35, alpha: 1).setFill()
            NSBezierPath(rect: rect).fill()
            return true
        }
        let margin: CGFloat = 14
        let outer = CGSize(width: size.width + 2 * margin, height: size.height + 2 * margin)
        let backing = Color(red: 0.26, green: 0.55, blue: 0.31)
        for scheme in [ColorScheme.light, .dark] {
            let files = (1...24).map {
                let media = file(Int64($0), watched: $0 == 2)
                return TitleDetailFile(id: media.id, url: media.url, title: media.title, season: media.season, episode: media.episode,
                                       duration: media.duration, watched: media.watched,
                                       frameThumbnailFile: folder.appendingPathComponent("fixture-still-\($0).png"))
            }
            let local = TitleDetailLocal(titleKey: "fixture-heading", displayTitle: "时轨之门", kind: .series,
                                         files: files, pinnedFileID: 1, isDrive: true)
            let (state, level) = try driveFixture(local, session: session)
            state.snapshotDetailFixture?.frames = Dictionary(uniqueKeysWithValues: files.compactMap { file in
                file.frameThumbnailFile.map { ($0, art) }
            })
            let open = DriveDetailScreen(session: session, state: state, level: level, host: .overlay, home: nil, size: size)
                .modifier(DriveBrowserPanelFrame(size: size))
                .environment(\.flayerFamily, .onVideo)
                .padding(margin)
            try mounted(open, size: outer, scheme: scheme, background: backing) { host, layout in
                let scroll = try #require(verticalScroll(in: host))
                let top = margin + FlayerMetrics.homeTopRowHeight
                let initial = try #require(layout.frames["detail.episodes.heading"])
                let waiting = max(0, initial.minY - top - 20)
                try setScroll(waiting, on: scroll, in: host)
                let resting = try #require(layout.frames["detail.episodes.heading"])
                #expect(resting.minY >= top + 12)
                #expect(layout.frames["drive.detail.episodes.pinnedGround"] == nil)
                let still = try #require(layout.frames["detail.episode.2.art"])
                let clean = try rgb(screenshot(host), in: outer, x: still.midX, y: still.midY)
                #expect(clean[0] - clean[1] > 0.35, "A real bright still was drawn before it passed behind the heading")

                let targetY = top + resting.height - 4
                let pinnedOffset = waiting + still.midY - targetY
                try setScroll(pinnedOffset, on: scroll, in: host)
                let ground = try #require(layout.frames["drive.detail.episodes.pinnedGround"])
                #expect(abs(ground.minX - margin) < 1 && abs(ground.maxX - margin - size.width) < 1,
                        "Measured the expanded material itself (\(ground)) inside the \(size.width) pt panel")
                let movedStill = try #require(layout.frames["detail.episode.2.art"])
                let y = ground.maxY - 4
                #expect(movedStill.minY + 2 < y && y < movedStill.maxY - 2,
                        "The sample has to be over the physical still, not over an empty row")
                let painted = try screenshot(host)
                let covered = try rgb(painted, in: outer, x: movedStill.midX, y: y)
                let base = try rgb(painted, in: outer, x: ground.maxX - 14, y: y)
                #expect(colorDistance(covered, clean) > 0.25)
                #expect(colorDistance(covered, base) < 0.06, "The heading paint, not the still, owns this pixel")
            }

            let short = TitleDetailLocal(titleKey: "fixture-short-heading", displayTitle: "晴空物语", kind: .series,
                                         files: [file(1)], pinnedFileID: 1, isDrive: true)
            let (shortState, shortLevel) = try driveFixture(short, session: session)
            let resting = DriveDetailScreen(session: session, state: shortState, level: shortLevel, host: .overlay, home: nil, size: size)
                .modifier(DriveBrowserPanelFrame(size: size))
                .environment(\.flayerFamily, .onVideo)
                .padding(margin)
            try mounted(resting, size: outer, scheme: scheme, background: backing) { host, layout in
                #expect(layout.frames["drive.detail.episodes.pinnedGround"] == nil)
                let painted = try screenshot(host)
                let y = margin + size.height - 1
                let edge = try rgb(painted, in: outer, x: outer.width / 2, y: y)
                let backdrop = try rgb(painted, in: outer, x: 2, y: y)
                #expect(colorDistance(edge, backdrop) > 0.12)
                for x in [margin + 1, outer.width - margin - 2] {
                    let corner = try rgb(painted, in: outer, x: x, y: y)
                    #expect(colorDistance(corner, backdrop) < colorDistance(edge, backdrop))
                }
            }
        }
    }

    @Test func actualTitlePageMatcherPassesTheImageActionOnlyForTheUnitsOwnPage() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("073-unit-match")
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = offscreenSession(in: folder)
        let size = CGSize(width: 900, height: 480)
        let layout = HomeLayout.frame(windowWidth: size.width, sidebarHidden: true)
        var parent = HomeFixtures.title("时轨之门.mkv")
        parent.key = "fixture-series"
        parent.memberKeys = [parent.key]
        parent.kind = .series
        func item(_ number: Int) -> HomeItem {
            var file = parent.resumeItem
            file.id = Int64(number)
            file.season = number
            file.episode = 1
            file.url = folder.appendingPathComponent("Season \(number)/01.mkv")
            return file
        }
        parent.items = [item(1), item(2)]
        parent.resumeItem = parent.items[0]
        var unit = parent
        unit.key = SeriesUnitScope.unitKey(anchorKey: parent.key, season: 2)
        unit.memberKeys = [unit.key]
        unit.items = [item(2)]
        unit.resumeItem = unit.items[0]

        @MainActor final class Receipt {
            var choosesImage: [Bool] = []
            var settings: [FlayerSettingsPane?] = []
        }
        let receipt = Receipt()
        session.onShowSettings = { receipt.settings.append($0) }
        for title in [unit, parent] {
            let screen = TitleDetailScreen(session: session, title: title, layout: layout, height: size.height,
                                           fixture: nil, selectPage: { _ in })
            let model = TitleDetailModel(title: title, home: nil)
            model.select(season: .numbered(2))
            #expect(model.selectedUnitScope?.season == 2)
            try await HomeMatchDialog.$inspectPresentation.withValue({ dialog in
                receipt.choosesImage.append(dialog.chooseImage != nil)
                dialog.openSettings?()
            }) {
                let run = try #require(screen.presentUnitMatch(for: model))
                await run.value
            }
        }
        #expect(receipt.choosesImage == [true, false])
        #expect(receipt.settings == [.general, .general])
    }

    private final class Probe {
        var policy = DrivePicturePolicy(persistHistory: true, onlineMatching: true, onlineNoticeAcknowledged: true)
        var details: [String] = []
        var seasons: [Int] = []
        var revokeDuringNextRead = false
    }

    private func model(_ probe: Probe) -> TitleDetailModel {
        let group = TitleDetailRelatedSeries(key: "related", folderName: "晴空物语", compositeKey: "related",
                                             compositeTitle: "晴空物语", tmdbSeriesID: "170", episodes: [file(2)])
        let local = TitleDetailLocal(titleKey: "base", displayTitle: "时轨之门", kind: .series, files: [file(1)],
                                     pinnedFileID: 1, isDrive: true, relatedSeries: [group])
        let output = DriveTitleDetailSource.Output(local: local, driveName: "Drive", folderTitle: "时轨之门",
                                                   sizes: [:], entries: [:], sidecars: [], query: nil, season: 1,
                                                   posterSeed: "test", posterTitle: "时轨之门")
        return TitleDetailModel(drive: DriveDetailBinding(output: output, historyOn: { probe.policy.persistHistory },
            allowsOnlineLookup: { probe.policy.allowsOnlineLookup }, relatedTVDetails: { id in
                probe.details.append(id)
                if probe.revokeDuringNextRead {
                    probe.revokeDuringNextRead = false
                    probe.policy.onlineMatching = false
                }
                return nil // A genuinely attempted, failed read; the denied cases must never get here.
            }, relatedTVSeason: { _, number, _ in
                probe.seasons.append(number)
                return nil
            }))
    }

    @Test func driveGroupDeniedByEachPrivacyGateDoesNotSpendItsFirstRequest() async throws {
        let blocked = [
            DrivePicturePolicy(persistHistory: true, onlineMatching: false, onlineNoticeAcknowledged: true),
            DrivePicturePolicy(persistHistory: true, onlineMatching: true, onlineNoticeAcknowledged: false),
            DrivePicturePolicy(persistHistory: false, onlineMatching: true, onlineNoticeAcknowledged: true),
        ]
        for policy in blocked {
            let probe = Probe()
            probe.policy = policy
            let detail = model(probe)
            detail.select(season: .related(key: "related"))
            if let wronglyStarted = detail.relatedDetailTasks["related"] { await wronglyStarted.value }
            #expect(probe.details.isEmpty && probe.seasons.isEmpty)
            #expect(detail.relatedDetailTasks["related"] == nil && detail.relatedEnrichments["related"] == nil)
            probe.policy = DrivePicturePolicy(persistHistory: true, onlineMatching: true, onlineNoticeAcknowledged: true)
            detail.select(season: .related(key: "related"))
            let read = try #require(detail.relatedDetailTasks["related"])
            await read.value
            #expect(probe.details == ["170"] && detail.relatedEnrichments["related"] == .unavailable)
        }
    }

    @Test func consentRevokedDuringDriveReadDoesNotReportAnOnlineFailure() async throws {
        let probe = Probe()
        probe.revokeDuringNextRead = true
        let detail = model(probe)
        detail.select(season: .related(key: "related"))
        let first = try #require(detail.relatedDetailTasks["related"])
        await first.value
        #expect(probe.details == ["170"] && detail.relatedEnrichments["related"] == nil)
        probe.policy.onlineMatching = true
        detail.select(season: .related(key: "related"))
        let second = try #require(detail.relatedDetailTasks["related"])
        await second.value
        #expect(probe.details == ["170", "170"] && detail.relatedEnrichments["related"] == .unavailable)
    }

    private func darkestLuminance(in image: CGImage, rect: CGRect, viewSize: CGSize) throws -> CGFloat {
        let sx = CGFloat(image.width) / viewSize.width
        let sy = CGFloat(image.height) / viewSize.height
        let cropRect = CGRect(x: max(0, floor(rect.minX * sx)), y: max(0, floor(rect.minY * sy)),
                              width: max(1, ceil(rect.width * sx)), height: max(1, ceil(rect.height * sy)))
            .intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let crop = try #require(image.cropping(to: cropRect))
        let rep = NSBitmapImageRep(cgImage: crop)
        var darkest: CGFloat = 1
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide {
                guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                let lum = 0.2126 * color.redComponent + 0.7152 * color.greenComponent + 0.0722 * color.blueComponent
                if lum < darkest { darkest = lum }
            }
        }
        return darkest
    }

    @Test func missingEpisodeAndFilmNamesUseSecondaryInkAndStayUnplayable() throws {
        let folder = try ArtworkTestSupport.scratchFolder("073-detail-missing")
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = offscreenSession(in: folder)
        let size = CGSize(width: 900, height: 320)

        func referenceLuminance(_ style: FlayerToken, text: String) throws -> CGFloat {
            var measured: CGFloat = 1
            let sample = Text(text).flayerFont(.cardTitle).foregroundStyle(style)
                .flayerLayoutProbe("ref")
            try mounted(sample, size: CGSize(width: 240, height: 48), scheme: .light, background: .white) { host, layout in
                let rect = try #require(layout.frames["ref"])
                measured = try darkestLuminance(in: try screenshot(host), rect: rect, viewSize: CGSize(width: 240, height: 48))
            }
            return measured
        }

        let secondaryLum = try referenceLuminance(FlayerPalette.textSecondary, text: "时轨之门")
        let disabledLum = try referenceLuminance(FlayerPalette.textDisabled, text: "时轨之门")
        #expect(disabledLum - secondaryLum > 0.15, "secondary \(secondaryLum) must be noticeably darker than disabled \(disabledLum)")

        // Missing episode row
        let missingEp = file(1)
        let presentEp = file(2)
        let epLocal = TitleDetailLocal(titleKey: "missing-ep", displayTitle: "时轨之门", kind: .series,
                                       files: [missingEp, presentEp], isDrive: true)
        let (epState, epLevel) = try driveFixture(epLocal, session: session)
        var epFixture = try #require(epState.snapshotDetailFixture)
        epFixture.missing = [missingEp.id]
        let epModel = TitleDetailModel(drive: epLevel.binding, fixture: epFixture)
        let epBody = TitleDetailSections(model: epModel, session: session, innerWidth: size.width - 2 * FlayerSpace.lg,
                                         compact: false, isOverlay: true)
            .padding(.horizontal, FlayerSpace.lg)
        try mounted(epBody, size: size, scheme: .light, background: .white) { host, layout in
            let titleRect = try #require(layout.frames["detail.episode.1.title"])
            let lum = try darkestLuminance(in: try screenshot(host), rect: titleRect, viewSize: size)
            #expect(abs(lum - secondaryLum) < 0.06, "episode missing name lum \(lum) vs secondary \(secondaryLum) / disabled \(disabledLum)")
            #expect(abs(lum - secondaryLum) < abs(lum - disabledLum))
            #expect(layout.frames["detail.episode.1.play"] == nil, "missing episode row must not show play button")
            #expect(layout.frames["detail.episode.2.play"] != nil, "present episode row keeps play button")
        }
        let epRows = TitleDetailEpisodes.rows(group: try #require(epLocal.seasons.first), local: epLocal, season: nil,
                                              tmdbReady: false, missing: [missingEp.id], drives: RemoteDriveRegistry())
        let missingEpRow = try #require(epRows.first(where: { $0.id == missingEp.id }))
        #expect(missingEpRow.isMissing)
        let epMenu = TitleDetailRowMenu.entries(
            isMissing: missingEpRow.isMissing, offersFromStart: missingEpRow.isResumable, canReveal: missingEpRow.canReveal,
            marking: .init(isWatched: missingEpRow.isWatched, includesCopyName: missingEpRow.isDrive),
            alternates: missingEpRow.alternates, canRemoveFromRecent: missingEpRow.canRemoveFromRecent
        )
        #expect(!epMenu.contains(.play) && !epMenu.contains(.playFromStart))

        // Missing film row
        let missingFilmFile = TitleDetailFile(id: 10, url: URL(string: "https://drive.invalid/film.mkv")!, title: "星环战记", duration: 5400)
        let presentFilmFile = TitleDetailFile(id: 11, url: URL(string: "https://drive.invalid/film2.mkv")!, title: "晴空物语", duration: 5400)
        let missingFilm = TitleDetailMemberFilm(id: "f-missing", file: missingFilmFile, lockedTMDBTVSeriesID: "10",
                                                matchedTitle: "星环战记", unitFolderName: "星环战记")
        let presentFilm = TitleDetailMemberFilm(id: "f-present", file: presentFilmFile, lockedTMDBTVSeriesID: "11",
                                                matchedTitle: "晴空物语", unitFolderName: "晴空物语")
        let filmLocal = TitleDetailLocal(titleKey: "missing-film", displayTitle: "星环战记", kind: .series,
                                         files: [missingFilmFile, presentFilmFile], isDrive: true,
                                         films: [missingFilm, presentFilm])
        let (state, level) = try driveFixture(filmLocal, session: session)
        var filmFixture = try #require(state.snapshotDetailFixture)
        filmFixture.missing = [missingFilmFile.id]
        filmFixture.selectedSeason = .films
        filmFixture.selectedFilmKey = presentFilm.id
        let filmModel = TitleDetailModel(drive: level.binding, fixture: filmFixture)
        let filmBody = TitleDetailSections(model: filmModel, session: session, innerWidth: size.width - 2 * FlayerSpace.lg,
                                           compact: false, isOverlay: true)
            .padding(.horizontal, FlayerSpace.lg)
        try mounted(filmBody, size: size, scheme: .light, background: .white) { host, layout in
            let titleRect = try #require(layout.frames["detail.film.10.title"])
            let lum = try darkestLuminance(in: try screenshot(host), rect: titleRect, viewSize: size)
            #expect(abs(lum - secondaryLum) < 0.06, "film missing name lum \(lum) vs secondary \(secondaryLum) / disabled \(disabledLum)")
            #expect(abs(lum - secondaryLum) < abs(lum - disabledLum))
            #expect(layout.frames["detail.film.10.play"] == nil, "missing film row must not show play button")
            #expect(layout.frames["detail.film.11.play"] != nil, "present film row keeps play button")
        }
    }

    @Test(arguments: [FlayerL10n.Language.en, .de])
    func singularAndPluralFilmLabelsInCardsDetailAndCinema(_ language: FlayerL10n.Language) throws {
        try FlayerL10n.$override.withValue(language) {
            let plural = language == .de ? "Filme" : "Films"
            // Card captions for a single series film use singular "Film"
            #expect(HomeCaption.seriesFilm(title: "星环战记").text == "Film · 星环战记")
            #expect(HomeCaption.seriesFilm(title: "Film 1").text == "Film 1")
            #expect(HomeCaption.seriesFilm(title: "").text == "Film")
            #expect(HomeCaption.seriesFilm(title: "星环战记").compactText == "Film")

            // Unmatched series film fallback title and single-film eyebrow use singular "Film"
            let filmFile = TitleDetailFile(id: 50, url: URL(string: "https://drive.invalid/Movie%202.mkv")!, title: "时轨之门", duration: 5400)
            let member = TitleDetailMemberFilm(id: "film-2", file: filmFile, descriptor: .init(partNumber: 2))
            let rows = TitleDetailFilms.rows(films: [member], matches: [:], movieDetails: [:], selectedFilmKey: member.id,
                                             missing: [], drives: RemoteDriveRegistry())
            let row = try #require(rows.first)
            #expect(row.title == "Film Ⅱ")

            // Group heading stays plural
            #expect(TitleDetailSections.episodeHeader(isFilms: true).title == plural)
            #expect(TitleDetailEpisodes.title(for: .films) == plural)

            // Cinema shelf of all films and its "显示全部" heading use plural; single title category stays singular
            let entry = CinemaEntry(id: "m1", title: "晴空物语", isFilm: true,
                                    vod: CinemaVODSnapshot(titleKey: "k-m1", title: "晴空物语", isFilm: true),
                                    addedAt: Date(timeIntervalSince1970: 1_750_000_000))
            let snapshot = CinemaCatalogBuilder.build(CinemaCatalogInput(entries: [entry]))
            let movieShelf = try #require(snapshot.shelves.first { $0.id == "movies" })
            #expect(movieShelf.title == plural)
            #expect(CinemaShelfJump.category(.movie).shelfTitle == plural)
            #expect(CinemaMediaCategory.movie.displayName == "Film")
        }
    }

    @Test func overlayCastSkeletonAndLoadedRowShareTheSameFirstPortraitEdgeAtLargestScale() throws {
        let folder = try ArtworkTestSupport.scratchFolder("073-detail-cast-overlay")
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = offscreenSession(in: folder)
        let size = CGSize(width: 560, height: 640)
        let scale = FlayerTextSize.largest.scale
        let overlayMargin = FlayerSpace.lg
        let inner = size.width - 2 * overlayMargin
        let local = TitleDetailLocal(titleKey: "cast-overlay", displayTitle: "时轨之门", kind: .series,
                                     files: [file(1)], isDrive: true)
        let (_, level) = try driveFixture(local, session: session)

        let loadingFixture = TitleDetailFixture(local: local, enrichment: .loading, drives: RemoteDriveRegistry())
        let loadingModel = TitleDetailModel(drive: level.binding, fixture: loadingFixture)
        var loadingPortraitX: CGFloat = 0
        try mounted(TitleDetailSections(model: loadingModel, session: session, innerWidth: inner, compact: false, isOverlay: true)
            .padding(.horizontal, overlayMargin), size: size, textScale: scale) { _, layout in
            loadingPortraitX = try #require(layout.frames["detail.cast.skeleton.portrait.0"]).minX
        }

        var details = TMDBTitleDetails()
        details.cast = (1...8).map { TMDBCastMember(id: $0, name: "晴空物语 \($0)", character: "时轨之门", profile: nil) }
        let loadedFixture = TitleDetailFixture(local: local, enrichment: .ready(details, freshness: .fresh), drives: RemoteDriveRegistry())
        let loadedModel = TitleDetailModel(drive: level.binding, fixture: loadedFixture)
        var loadedPortraitX: CGFloat = 0
        try mounted(TitleDetailSections(model: loadedModel, session: session, innerWidth: inner, compact: false, isOverlay: true)
            .padding(.horizontal, overlayMargin), size: size, textScale: scale) { _, layout in
            loadedPortraitX = try #require(layout.frames["detail.cast.portrait.0"]).minX
        }

        let itemWidth = FlayerMetrics.widened(FlayerMetrics.detailCastItemWidth, scale: scale)
        let expectedPortraitX = overlayMargin - TitleDetailLayout.castLeadingOutset(itemWidth: itemWidth, horizontalMargin: overlayMargin)
            + TitleDetailLayout.castLeadingInset(itemWidth: itemWidth)
        #expect(abs(loadingPortraitX - loadedPortraitX) <= 0.7, "skeleton \(loadingPortraitX) vs loaded \(loadedPortraitX)")
        #expect(abs(loadedPortraitX - expectedPortraitX) <= 0.7, "loaded \(loadedPortraitX) vs expected \(expectedPortraitX)")
        #expect(loadedPortraitX - TitleDetailLayout.castLeadingInset(itemWidth: itemWidth) >= FlayerSpace.sm - 0.5)

        // On the full page (margin 32), the portrait stays right at homeMargin even at the largest scale.
        let pageMargin = FlayerMetrics.homeMargin
        let pageOutset = TitleDetailLayout.castLeadingOutset(itemWidth: itemWidth, horizontalMargin: pageMargin)
        #expect(pageOutset == TitleDetailLayout.castLeadingInset(itemWidth: itemWidth))
    }
}
