import AppKit
import SwiftUI
import Testing
@testable import Flayer

/// The title page of 影视 on the window's ground: where its parts stand, and that a click does what the row says.
@Suite("VOD title page in the room", .serialized)
@MainActor struct VodDetailRoomTests {
    private func data(labels: [String], lines: Int = 1, film: Bool = false) -> VodDetailData {
        let source = VodSource(name: "A", baseURL: URL(string: "https://a.invalid")!, enabled: true)
        let list = (0..<lines).map { n in
            VodPlayLine(index: n, name: "HD\(n)", episodes: labels.enumerated().map {
                VodEpisode(number: $0.offset + 1, label: $0.element, streamURL: URL(string: "https://v.invalid/\(n)/\($0.offset + 1)")!)
            })
        }
        let offer = VodOffer(source: source, vodID: "fixture", title: "时轨之门", year: 2024, lines: list, detailLoaded: true) // l10n-ignore
        var data = VodDetailData(title: .init(id: "fixture", titleKey: "fixture", title: offer.title, year: 2024, offers: [offer]))
        // An episode can be played only from a line the store has chosen.
        data.chosen = VodDetailRules.allSelections(data.title).first
        return data
    }

    /// The page laid out for a window of 720 points, in a stage high enough for all of it: the head grows with the window.
    private func whole(_ body: VodDetailBody) async -> RoomPageStage {
        let frame = RoomLayout.frame(windowSize: CGSize(width: 1180, height: 720), sidebarHidden: true)
        return await RoomPageStage(body.environment(\.roomFrame, frame), size: CGSize(width: 1180, height: 1400))
    }

    private func numbers(_ count: Int) -> [String] { (1...count).map(String.init) }

    // MARK: The field of episodes

    @Test func numbersStandInCellsOfOneSizeAndNoNameIsCut() {
        let column = RoomMetrics.textColumn + RoomMetrics.beamLead
        let plain = VodEpisodeField.fit(numbers(240), available: column, textScale: 1)
        #expect(plain == VodEpisodeField(cellWidth: 52, columns: 12))

        let names = numbers(9) + ["2024-03-02", "番外 上"] // l10n-ignore
        let dated = VodEpisodeField.fit(names, available: column, textScale: 1)
        let font = FlayerFit.nsFont(.roomButton, scale: 1)
        for name in names { #expect(FlayerFit.textWidth(name, font: font) + RoomMetrics.beamLead + FlayerSpace.xs <= dated.cellWidth, "\(name)") }
        #expect(dated.columns >= 2 && dated.cellWidth * CGFloat(dated.columns) <= column)

        let long = VodEpisodeField.fit([String(repeating: "长", count: 60)], available: column, textScale: 1) // l10n-ignore
        #expect(long == VodEpisodeField(cellWidth: column, columns: 1))
    }

    @Test func everyEpisodeOfAPageHasItsCellAndAClickPlaysIt() async throws {
        var played: [Int] = []
        var actions = VodDetailActions()
        actions.playEpisode = { played.append($0) }
        let stage = await RoomPageStage(VodDetailBody(data: data(labels: numbers(24)), actions: actions), size: CGSize(width: 1180, height: 900))
        defer { stage.close() }
        let first = try #require(stage.frames["vod.episode.cell.1"]), thirteenth = try #require(stage.frames["vod.episode.cell.13"])
        #expect(abs(first.width - 52) < 0.5 && abs(first.height - 40) < 0.5)
        #expect(abs(thirteenth.minX - first.minX) < 0.5 && abs(thirteenth.minY - first.maxY) < 0.5, "twelve in a row")
        let heading = try #require(stage.frames["vod.heading.episodes"])
        #expect(abs(first.minX + RoomMetrics.beamLead - heading.minX) < 0.5, "the numbers stand under their heading")
        for number in 1...24 { #expect(stage.frames["vod.episode.cell.\(number)"] != nil, "\(number)") }
        try await stage.click("vod.episode.cell.5")
        #expect(played == [5])
    }

    @Test func aLongNameWrapsInItsOwnRowInsteadOfBeingCut() async throws {
        let long = String(repeating: "雾港的回声 ", count: 24) // l10n-ignore
        let stage = await RoomPageStage(VodDetailBody(data: data(labels: ["1", long]), actions: .init()), size: CGSize(width: 1180, height: 900))
        defer { stage.close() }
        let first = try #require(stage.frames["vod.episode.cell.1"]), second = try #require(stage.frames["vod.episode.cell.2"])
        #expect(second.minY >= first.maxY - 0.5 && abs(second.minX - first.minX) < 0.5)
        #expect(second.height > first.height + 10, "the name takes the lines it needs: \(second)")
    }

    @Test func aLongSeriesKeepsItsPagesOfFifty() async throws {
        let stage = await whole(VodDetailBody(data: data(labels: numbers(240)), actions: .init()))
        defer { stage.close() }
        #expect(stage.frames["vod.episode.cell.50"] != nil && stage.frames["vod.episode.cell.51"] == nil)
        let word = try #require(stage.frames["roomWords.201–240"])
        stage.forget()
        try await stage.click(at: CGPoint(x: word.midX, y: word.midY))
        #expect(stage.frames["vod.episode.cell.201"] != nil && stage.frames["vod.episode.cell.240"] != nil && stage.frames["vod.episode.cell.1"] == nil)
    }

    /// Many hundred episodes: the pages no longer fit in a line and become a menu with every one of them.
    @Test func thePagesOfAVeryLongSeriesAreAMenuThatLeadsToEveryOne() async throws {
        var d = data(labels: numbers(1_200))
        d.watch.resumeEpisode = 1_127
        d.watch.progressByEpisode = [1_127: 0.4]
        let stage = await whole(VodDetailBody(data: d, actions: .init()))
        defer { stage.close() }
        let menu = try #require(stage.frames["vod.detail.episodePagesMenu"])
        #expect(menu.width > 0 && menu.width < 200 && stage.frames["vod.episode.cell.1127"] != nil)
        #expect(!stage.frames.keys.contains { $0.hasPrefix("roomWords.") }, "no line that scrolls")
        for number in [1_101, 1_111, 1_127, 1_148] {
            let cell = try #require(stage.frames["vod.episode.cell.\(number)"])
            #expect(abs(cell.height - RoomMetrics.episodeCell.height) < 0.5, "\(number) stands in one line: \(cell)")
        }
        let words = VodEpisodesSection.pageWords(total: 1_200)
        #expect(words.map(\.id) == Array(0..<24) && words.first?.title == "1–50" && words.last?.title == "1151–1200")
        #expect(VodEpisodePagesMenu(words: words, selection: .constant(22)).current?.title == "1101–1150")
        #expect(VodEpisodePagesMenu(words: words, selection: .constant(40)).current?.id == 23)

        let short = await whole(VodDetailBody(data: data(labels: numbers(240)), actions: .init()))
        defer { short.close() }
        #expect(short.frames["vod.detail.episodePagesMenu"] == nil && short.frames["roomWords.1–50"] != nil)
    }

    /// Hands over a menu that would open while `body` runs, instead of opening it: an open one waits for the real pointer. SwiftUI opens its
    /// menus in a way of its own, so every way a menu has is taken.
    private func insteadOfAnOpenMenu(_ opens: @escaping @MainActor (NSMenu) -> Void, _ body: () async throws -> Void) async throws {
        var count: UInt32 = 0
        let methods = try #require(class_copyMethodList(NSMenu.self, &count))
        defer { free(methods) }
        let ways = (0..<Int(count)).map { methods[$0] }.filter { NSStringFromSelector(method_getName($0)).lowercased().hasPrefix("popup") || NSStringFromSelector(method_getName($0)).hasPrefix("_popUp") }
        #expect(!ways.isEmpty)
        let open: @convention(block) (NSMenu) -> Int = { menu in MainActor.assumeIsolated { opens(menu) }; return 0 }
        let kept = ways.map { ($0, method_setImplementation($0, imp_implementationWithBlock(open))) }
        defer { for (method, original) in kept { imp_removeBlock(method_setImplementation(method, original)) } }
        try await body()
    }

    /// The menu itself, taken from AppKit as it would open: every page is in it, and choosing one shows its episodes.
    @Test func theMenuOfThePagesHoldsEveryPageAndChoosingOneTurnsToIt() async throws {
        var d = data(labels: numbers(1_200))
        d.watch.resumeEpisode = 1_127
        let stage = await whole(VodDetailBody(data: d, actions: .init()))
        defer { stage.close() }
        #expect(stage.frames["vod.episode.cell.1127"] != nil && stage.frames["vod.episode.cell.601"] == nil)
        let wanted = VodEpisodesSection.pageWords(total: 1_200).map(\.title)
        #expect(wanted.count == 24)
        let menu = try #require(stage.frames["vod.detail.episodePagesMenu"]), place = CGPoint(x: menu.midX, y: menu.midY)
        for (title, first, gone) in [("601–650", 601, 1_127), ("1–50", 1, 601), ("1151–1200", 1_151, 1)] {
            var titles: [String]?
            stage.forget()
            await stage.settle()
            stage.host.needsLayout = true
            try await insteadOfAnOpenMenu({ menu in
                guard titles == nil else { return }
                menu.update()
                titles = menu.items.map(\.title).filter { $0.contains("–") }
                if let index = menu.items.firstIndex(where: { $0.title == title }) { menu.performActionForItem(at: index) }
            }) { try await stage.click(at: place) }
            #expect(try #require(titles, "no menu opened") == wanted)
            #expect(await stage.until { stage.frames["vod.episode.cell.\(first)"] != nil }, "\(title)")
            #expect(stage.frames["vod.episode.cell.\(gone)"] == nil && stage.frames["vod.episode.cell.\(first + 49)"] != nil, "\(title)")
        }
    }

    // MARK: The lines

    @Test func aClickUsesTheLineAndAFailedOneSaysWhyAndDoesNothing() async throws {
        var d = data(labels: numbers(3), lines: 3)
        let all = VodDetailRules.allSelections(d.title)
        try #require(all.count == 3)
        d.probes[all[0]] = .init(selection: all[0], playable: true, episodeCount: 3, resolutionHeight: 1080, measuredBytesPerSecond: 5_800_000)
        d.probes[all[1]] = .init(selection: all[1], playable: false, episodeCount: 3, failure: .timeout)
        let rows = VodDetailRules.lineGroups(d).flatMap(\.rows)
        var chosen: [VodLineSelection?] = []
        var actions = VodDetailActions()
        actions.selectLine = { chosen.append($0) }
        let stage = await whole(VodDetailBody(data: d, actions: actions))
        defer { stage.close() }
        for row in rows {
            let frame = try #require(stage.frames["vod.line.row.\(row.id)"])
            #expect(frame.height >= RoomMetrics.lineHeight - 0.5 && frame.width <= RoomMetrics.lineWidth + 0.5)
            try await stage.click("vod.line.row.\(row.id)")
        }
        #expect(chosen == [all[0], all[2]], "the failed line in the middle takes no click")
        #expect(VodUnavailableLineRow(row: rows[1]).reason.contains(FL("超时")))
        try await stage.click("vod.line.row.auto")
        #expect(chosen.count == 3 && chosen[2] == nil)
    }

    @Test func theColumnsOfALineHoldEverythingItsStatusSays() throws {
        var d = data(labels: numbers(3))
        let line = try #require(VodDetailRules.allSelections(d.title).first)
        let result = VodLineProbeResult(selection: line, playable: true, episodeCount: 1, resolutionHeight: 720, bandwidthBitsPerSecond: 40_000_000,
                                        measuredBytesPerSecond: 2_000_000)
        d.probes[line] = result
        let row = try #require(VodDetailRules.lineGroups(d).first?.rows.first)
        let facts = VodDetailRules.lineFacts(row, result: result)
        #expect(facts.quality == "720p" && facts.speed == FlayerFileFacts.speed(2_000_000))
        #expect([facts.quality, facts.speed, facts.rest].compactMap { $0 }.joined(separator: " · ") == row.subtitle)
        #expect(!row.warnings.isEmpty && row.warnings.allSatisfy { facts.rest.contains($0) })
        #expect(VodDetailRules.lineFacts(row, result: nil) == VodLineFacts(rest: row.subtitle))
    }

    // MARK: What is drawn

    /// The whole page on a dark ground, with a patch of each ink it is compared with.
    private func drawn(_ d: VodDetailData, reasons: Bool = false) async throws -> (stage: RoomPageStage, picture: NSBitmapImageRep) {
        let frame = RoomLayout.frame(windowSize: CGSize(width: 1180, height: 720), sidebarHidden: true)
        let body = VodDetailBody(data: d, actions: .init(), reasonsExpanded: reasons, reasons: reasons ? VodLineReasonRules.model(for: d) : nil)
        let stage = await RoomPageStage(ZStack(alignment: .topTrailing) {
            Color(red: 0.08, green: 0.10, blue: 0.12)
            body.environment(\.roomFrame, frame)
            HStack {
                Rectangle().fill(FlayerPalette.warningText).frame(width: 12, height: 12).flayerLayoutProbe("ink.warningText")
                Rectangle().fill(FlayerPalette.warning).frame(width: 12, height: 12).flayerLayoutProbe("ink.warning")
            }
        }, size: CGSize(width: 1180, height: 1400))
        return (stage, try stage.picture())
    }

    private func color(_ picture: NSBitmapImageRep, _ point: CGPoint) throws -> NSColor {
        let scale = CGFloat(picture.pixelsWide) / picture.size.width
        return try #require(picture.colorAt(x: Int(point.x * scale), y: Int(point.y * scale))?.usingColorSpace(.sRGB))
    }

    private func pixels(_ picture: NSBitmapImageRep, _ rect: CGRect) throws -> [NSColor] {
        var all: [NSColor] = []
        for y in stride(from: rect.minY + 0.25, to: rect.maxY, by: 0.5) {
            for x in stride(from: rect.minX + 0.25, to: rect.maxX, by: 0.5) { all.append(try color(picture, CGPoint(x: x, y: y))) }
        }
        try #require(!all.isEmpty)
        return all
    }

    private func light(_ color: NSColor) -> CGFloat { (color.redComponent + color.greenComponent + color.blueComponent) / 3 }
    private func brightest(_ picture: NSBitmapImageRep, _ rect: CGRect) throws -> CGFloat { try pixels(picture, rect).map(light).max() ?? 0 }
    private func distance(_ picture: NSBitmapImageRep, _ rect: CGRect, to ink: NSColor) throws -> CGFloat {
        try pixels(picture, rect).map {
            max(abs($0.redComponent - ink.redComponent), abs($0.greenComponent - ink.greenComponent), abs($0.blueComponent - ink.blueComponent))
        }.min() ?? 1
    }
    private static let ground: CGFloat = 0.10

    @Test func theWatchedEpisodesAreAStepDarkerAndTheCurrentOneLiesInLight() async throws {
        var d = data(labels: numbers(24))
        d.watch.watchedEpisodes = Set(1...4)
        d.watch.progressByEpisode = [5: 0.4]
        d.watch.resumeEpisode = 5
        let (stage, picture) = try await drawn(d)
        defer { stage.close() }
        func cell(_ number: Int) throws -> CGRect { try #require(stage.frames["vod.episode.cell.\(number)"]) }
        let watched = try brightest(picture, cell(4)), next = try brightest(picture, cell(8))
        #expect(watched > Self.ground + 0.3 && next > watched + 0.08, "4 is there and darker than 8: \(watched) \(next)")
        func edge(_ number: Int) throws -> CGFloat { let c = try cell(number); return light(try color(picture, CGPoint(x: c.minX + 6, y: c.minY + 8))) }
        #expect(try edge(5) > edge(6) + 0.1, "the light begins at the left of 5")
        #expect(abs(try edge(4) - edge(6)) < 0.02, "and is nowhere else")
    }

    @Test func theColumnsOfTheLinesStandUnderEachOtherAndAreDrawn() async throws {
        var d = data(labels: numbers(3), lines: 2)
        for (index, line) in VodDetailRules.allSelections(d.title).enumerated() {
            d.probes[line] = .init(selection: line, playable: true, episodeCount: 3, resolutionHeight: [1080, 720][index],
                                   measuredBytesPerSecond: [5_800_000, 2_100_000][index])
        }
        let rows = VodDetailRules.lineGroups(d).flatMap(\.rows)
        try #require(rows.count == 2)
        let (stage, picture) = try await drawn(d)
        defer { stage.close() }
        for part in ["quality", "speed"] {
            let places = try rows.map { try #require(stage.frames["vod.line.\(part).\($0.id)"]) }
            #expect(abs(places[0].minX - places[1].minX) < 0.5, "\(part)")
            for place in places { #expect(try brightest(picture, place) > Self.ground + 0.3, "\(part) is drawn") }
        }
        let quality = try #require(stage.frames["vod.line.quality.\(rows[0].id)"]), speed = try #require(stage.frames["vod.line.speed.\(rows[0].id)"])
        let row = try #require(stage.frames["vod.line.row.\(rows[0].id)"])
        let name = CGRect(x: row.minX + RoomMetrics.beamLead + RoomMetrics.lineGlyphWidth, y: row.minY, width: 40, height: row.height)
        #expect(try brightest(picture, name) > Self.ground + 0.4 && name.maxX < quality.minX && quality.maxX <= speed.minX)
    }

    /// What `Vod073TitleTests` measures on the plates of the player's menu, on the page.
    @Test func theChosenLineThatFailedLiesInLightAndSaysWhy() async throws {
        var d = data(labels: numbers(3), lines: 2)
        let all = VodDetailRules.allSelections(d.title)
        d.manual = all[0]
        d.probes[all[0]] = .init(selection: all[0], playable: false, episodeCount: 3, failure: .notVideo)
        d.probes[all[1]] = .init(selection: all[1], playable: false, episodeCount: 3, failure: .unreachable)
        let rows = VodDetailRules.lineGroups(d).flatMap(\.rows)
        let chosen = try #require(rows.first { $0.isSelected && !$0.isEnabled }), other = try #require(rows.first { !$0.isSelected && !$0.isEnabled })
        let (stage, picture) = try await drawn(d)
        defer { stage.close() }
        func edge(_ id: String) throws -> CGFloat {
            let row = try #require(stage.frames["vod.line.row.\(id)"])
            return light(try color(picture, CGPoint(x: row.minX + 6, y: row.minY + 6)))
        }
        #expect(try edge(chosen.id) > edge(other.id) + 0.08 && edge(chosen.id) > edge("auto") + 0.08, "the light is on the chosen one")
        for row in [chosen, other] {
            let reason = try #require(stage.frames["vod.line.status.\(row.id)"])
            #expect(try reason.width > 20 && brightest(picture, reason) > Self.ground + 0.4, "the reason is drawn")
        }
    }

    @Test func theWarningOfALineIsDrawnInTheInkOfWarnings() async throws {
        var d = data(labels: numbers(3))
        let line = try #require(VodDetailRules.allSelections(d.title).first)
        d.probes[line] = .init(selection: line, playable: true, episodeCount: 1)
        let row = try #require(VodDetailRules.lineGroups(d).first?.rows.first)
        try #require(row.isEnabled && row.warnings.count == 1)
        let (stage, picture) = try await drawn(d)
        defer { stage.close() }
        let status = try #require(stage.frames["vod.line.status.\(row.id)"])
        try expectWarningInk(stage, picture, status)
    }

    @Test func theReasonOfAnExcludedLineIsDrawnInTheInkOfWarnings() async throws {
        var d = data(labels: numbers(3), lines: 2)
        let all = VodDetailRules.allSelections(d.title)
        d.reasons = [
            .init(sourceID: all[0].sourceID, line: all[0], eligible: true, reason: .chosen, rank: 1, rankScorePercent: 100,
                  healthPercent: 100, resolutionHeight: 1080, bitrate: nil, episodeCount: 3, fluencyBand: nil),
            .init(sourceID: all[1].sourceID, line: all[1], eligible: false, reason: .notVideo, rank: nil, rankScorePercent: 0,
                  healthPercent: 0, resolutionHeight: nil, bitrate: nil, episodeCount: 0, fluencyBand: nil),
        ]
        let model = try #require(VodLineReasonRules.model(for: d))
        let (stage, picture) = try await drawn(d, reasons: true)
        defer { stage.close() }
        let chosen = try #require(model.ranked.first), excluded = try #require(model.excluded.first)
        let ranked = try #require(stage.frames["vod.line.reason.badge.\(chosen.id)"]), warning = try #require(stage.frames["vod.line.reason.warning.\(excluded.id)"])
        #expect(try brightest(picture, ranked) > Self.ground + 0.4)
        try expectWarningInk(stage, picture, warning)
    }

    private func expectWarningInk(_ stage: RoomPageStage, _ picture: NSBitmapImageRep, _ place: CGRect) throws {
        func swatch(_ id: String) throws -> NSColor { let r = try #require(stage.frames[id]); return try color(picture, CGPoint(x: r.midX, y: r.midY)) }
        let text = try distance(picture, place, to: swatch("ink.warningText"))
        #expect(text < 0.075, "the words have the ink of warnings: \(text)")
    }

    // MARK: The head

    @Test func theFirstEpisodesAreOnTheFirstScreenAndTheButtonsWorkInALowWindow() async throws {
        let wide = CGSize(width: 1180, height: 720)
        let stage = await RoomPageStage(VodDetailBody(data: data(labels: numbers(24)), actions: .init()), size: wide)
        let play = try #require(stage.frames["vod.detail.play"]), cell = try #require(stage.frames["vod.episode.cell.13"])
        #expect(play.minY > RoomMetrics.pageTop && cell.maxY < wide.height, "two rows of episodes: \(cell)")
        stage.close()

        var d = data(labels: numbers(24))
        d.watch.resumeEpisode = 5
        d.watch.progressByEpisode = [5: 0.4]
        d.watch.resumePosition = 560
        d.inCinema = false
        d.follow = .init(kind: .follow, recordID: nil, titleName: d.title.title)
        try await FlayerL10n.$override.withValue(.de) {
            let low = await RoomPageStage(VodDetailBody(data: d, actions: .init()), size: CGSize(width: 640, height: 400), textScale: FlayerTextSize.largest.scale)
            defer { low.close() }
            for id in ["vod.detail.play", "vod.detail.follow", "vod.detail.cinema"] {
                let button = try #require(low.frames[id])
                #expect(button.minX >= 0 && button.maxX <= 640 && button.height >= RoomMetrics.heroButton - 0.5, "\(id) \(button)")
            }
        }
    }

    /// The same low window with room below it, so that every button can be reached without scrolling: none lies on another, each answers.
    @Test func eachButtonOfALowWindowTakesItsOwnClick() async throws {
        var d = data(labels: numbers(24))
        d.watch.resumeEpisode = 5
        d.watch.progressByEpisode = [5: 0.4]
        d.watch.resumePosition = 560
        d.inCinema = false
        d.follow = .init(kind: .follow, recordID: nil, titleName: d.title.title)
        var clicked: [String] = []
        var actions = VodDetailActions()
        actions.play = { clicked.append("play \($0.episode)") }
        actions.follow = { clicked.append("follow") }
        actions.toggleCinema = { clicked.append("cinema") }
        try await FlayerL10n.$override.withValue(.de) {
            let frame = RoomLayout.frame(windowSize: CGSize(width: 640, height: 400), sidebarHidden: true)
            let stage = await RoomPageStage(VodDetailBody(data: d, actions: actions).environment(\.roomFrame, frame), size: CGSize(width: 640, height: 1400),
                                            textScale: FlayerTextSize.largest.scale)
            defer { stage.close() }
            let ids = ["vod.detail.play", "vod.detail.follow", "vod.detail.cinema"]
            let places = try ids.map { try #require(stage.frames[$0], "\($0)") }
            for (index, place) in places.enumerated() {
                #expect(place.minX >= 0 && place.maxX <= 640)
                for other in places[(index + 1)...] { #expect(!place.intersects(other), "\(place) \(other)") }
            }
            for id in ids { try await stage.click(id) }
        }
        #expect(clicked == ["play 5", "follow", "cinema"])
    }

    /// Four buttons, as when no line opens: at 700 points they stand in two rows beside the poster and not on it.
    @Test func theButtonsOfATitleNoLineOfWhichOpensEndBeforeThePoster() async throws {
        let sample = VodDetailSample.linesFailed
        guard case .detail(let fixture) = sample.presentation() else { Issue.record("no page"); return }
        try #require(VodDetailRules.canFallbackPlay(fixture.data))
        let size = CGSize(width: 700, height: 900)
        let layout = RoomLayout.frame(windowSize: size)
        let poster = try #require(RoomGroundMaker.posterFrame(RoomGeometry(size: size, contentX: layout.contentX)))
        let stage = await RoomPageStage(VodDetailBody(data: fixture.data, poster: fixture.poster, actions: .init()), size: size)
        defer { stage.close() }
        let buttons = try ["play", "force", "reprobe"].map { try #require(stage.frames["vod.detail.\($0)"], "\($0)") }
        for button in buttons { #expect(button.maxX < poster.minX, "\(button) \(poster)") }
        #expect(buttons[2].minY > buttons[0].maxY, "a second row")
        #expect(!buttons[0].intersects(buttons[1]) && !buttons[1].intersects(buttons[2]))
    }

    /// The poster of the ground has an edge, unlike a still: the plot ends before it at every width where the two stand side by side.
    @Test func thePlotEndsBeforeThePosterBesideIt() async throws {
        var d = data(labels: numbers(3))
        d.title.overview = String(repeating: "雾港的回声 ", count: 40) // l10n-ignore
        let picture = NSImage(size: NSSize(width: 200, height: 300))
        for size in [CGSize(width: 700, height: 900), CGSize(width: 1180, height: 760), CGSize(width: 1600, height: 1000)] {
            let frame = RoomLayout.frame(windowSize: size)
            let poster = try #require(RoomGroundMaker.posterFrame(RoomGeometry(size: size, contentX: frame.contentX)))
            let stage = await RoomPageStage(VodDetailBody(data: d, poster: picture, actions: .init()), size: size)
            defer { stage.close() }
            let words = try #require(stage.frames["vod.detail.words"])
            #expect(words.width >= RoomMetrics.vodWordsMinimum && words.maxX < poster.minX, "\(size): \(words) \(poster)")
        }
        #expect(VodDetailRules.wordsWidth(beside: RoomLayout.frame(windowSize: CGSize(width: 640, height: 400))) == nil, "no poster there")
    }

    @Test func theProgressLineSaysWhatIsLeftOfTheEpisodeToGoOnWith() throws {
        var watch = VodTitleWatchSummary.empty
        #expect(VodDetailRules.heroProgress(watch) == nil)
        watch.resumeEpisode = 5
        watch.progressByEpisode = [5: 0.4]
        watch.resumePosition = 1_200
        let progress = try #require(VodDetailRules.heroProgress(watch))
        #expect(progress.fraction == 0.4 && progress.remaining == HomeRules.remainingText(seconds: 1_800))
    }

    @Test func aNewPageOfTheTitleShowsItsPosterAndWaitsForOneThatIsOnItsWay() async {
        let picture = NSImage(size: NSSize(width: 200, height: 300), flipped: false) { rect in
            NSColor.orange.setFill(); rect.fill(); return true
        }
        let ground = RoomStage()
        ground.makesInPlace = true
        ground.show(RoomSubject(id: "before", source: .pictures(still: nil, poster: picture)))
        let waiting = await RoomPageStage(VodDetailBody(data: data(labels: ["1", "2"]), awaitsPoster: true, actions: .init()).environment(\.roomStage, ground),
                                          size: CGSize(width: 1000, height: 700))
        #expect(ground.subject.id == "before", "the ground stays until the poster is there")
        waiting.close()
        let shown = await RoomPageStage(VodDetailBody(data: data(labels: ["1", "2"]), poster: picture, actions: .init()).environment(\.roomStage, ground),
                                        size: CGSize(width: 1000, height: 700))
        #expect(ground.subject.id == "fixture")
        shown.close()
    }

    // MARK: Saving to a drive

    /// The lowest window with the longest words: the buttons of the two dialogs before a save stay in it, and what is above them scrolls.
    @Test func theSaveDialogsKeepTheirButtonsInTheLowestWindow() async throws {
        let size = CGSize(width: 640, height: 400), scale = FlayerTextSize.largest.scale
        let review = VodPanSouSaveReview(title: "晴空物语", subtitle: "Fixture", fileCount: "12", totalSize: "8 GB", location: "Fixture/Fixture", freeSpace: "100 GB", // l10n-ignore
                                         warnings: [VodPanSouSaveText.wasUncertain, VodPanSouSaveText.tookTooLong], notes: [VodPanSouSaveText.savesAll])
        var listing = VodPanSouFolderListing(location: "Fixture", reading: .done)
        listing.folders = (0..<20).map { .init(id: "\($0)", name: "Fixture \($0)") }
        try await FlayerL10n.$override.withValue(.de) {
            let dialogs: [(String, AnyView)] = [
                ("save", AnyView(VodPanSouSaveSheetView(review: review, finish: { _ in }))),
                ("folder", AnyView(VodPanSouFolderForm(listing: listing, actions: .init(), rows: VodPanSouFolderForm.fewestRows)))]
            for (name, dialog) in dialogs {
                let stage = await RoomPageStage(dialog.environment(\.roomDialogRoom, size.height).frame(width: 600).frame(maxHeight: .infinity, alignment: .top),
                                                size: size, textScale: scale)
                defer { stage.close() }
                let row = try #require(stage.frames["dialog.buttons"], "\(name)"), title = try #require(stage.frames["dialog.title"], "\(name)")
                #expect(row.maxY <= size.height && row.minY > title.minY && row.minX >= 0 && row.maxX <= size.width, "\(name): \(row)")
            }
        }
    }

    // MARK: The source manager

    @Test func aRowDroppedOnAnotherTakesItsPlace() throws {
        let ids = (0..<4).map { _ in UUID() }
        func after(_ dragged: Int, on target: Int) -> [UUID]? {
            guard let move = VodSourceManagerSections.dropMove(ids[dragged], on: ids[target], in: ids) else { return nil }
            var list = ids
            list.move(fromOffsets: move.offsets, toOffset: move.destination)
            return list
        }
        #expect(after(0, on: 2) == [ids[1], ids[2], ids[0], ids[3]] && after(3, on: 1) == [ids[0], ids[3], ids[1], ids[2]])
        #expect(after(0, on: 3)?.last == ids[0] && after(3, on: 0)?.first == ids[3])
        #expect(after(1, on: 1) == nil && VodSourceManagerSections.dropMove(UUID(), on: ids[0], in: ids) == nil)
    }

    /// The switch of a row stands at its right end, in one line with those of the other rows, and a click on it reaches its own source.
    @Test func aClickOnTheSwitchOfARowReachesItsSource() async throws {
        let rows = (0..<2).map { VodSourceRow(id: UUID(), name: "Fixture \($0)", host: "a.example.invalid", enabled: true, outcome: .none, canMoveUp: true, canMoveDown: true) }
        var changed: [UUID] = []
        var actions = VodSourceManagerActions()
        actions.setEnabled = { id, on in if !on { changed.append(id) } }
        let sections = VodSourceManagerSections(rows: rows, draft: .constant(.empty), actions: actions, dragsRows: true)
        let stage = await RoomPageStage(Form { Section { ForEach(rows) { row in sections.sourceRow(row, isFirst: false).flayerLayoutProbe("row.\(row.name)") } } }
            .formStyle(RoomToolFormStyle()), size: CGSize(width: 520, height: 300))
        defer { stage.close() }
        for row in rows {
            let frame = try #require(stage.frames["row.\(row.name)"])
            #expect(abs(frame.maxX - (520 - RoomMetrics.toolInset)) < 1)
            try await stage.click(at: CGPoint(x: frame.maxX - 12, y: frame.midY))
        }
        #expect(changed == rows.map(\.id))
    }
}
