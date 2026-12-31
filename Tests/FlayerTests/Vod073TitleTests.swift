import AppKit
import SwiftUI
import Testing
@testable import Flayer

/// Local value fixtures only. The AppKit hosts are never ordered on screen.
@Suite("VOD 073: title, phases of the header, hero contrast and episode marks", .serialized)
@MainActor struct Vod073TitleTests {
    private final class Frames { var value: [String: CGRect] = [:] }

    private func data(episodes: Int, lines: Int = 1) -> VodDetailData {
        let source = VodSource(name: "A", baseURL: URL(string: "https://a.invalid")!, enabled: true)
        let list = (0..<lines).map { n in
            VodPlayLine(index: n, name: "HD\(n)", episodes: (1...episodes).map {
                VodEpisode(number: $0, label: String($0), streamURL: URL(string: "https://v.invalid/\(n)/\($0)")!)
            })
        }
        let offer = VodOffer(source: source, vodID: "fixture", title: "时轨之门", year: 2024, lines: list, detailLoaded: true) // l10n-ignore
        return VodDetailData(title: .init(id: "fixture", titleKey: "fixture", title: offer.title, year: 2024, offers: [offer]))
    }

    private func host<V: View, R>(_ view: V, width: CGFloat, height: CGFloat, frames: Frames = Frames(),
                                  reduceTransparency: Bool = false,
                                  inspect: (NSView) throws -> R) rethrows -> R {
        _ = NSApplication.shared
        let root = NSHostingView(rootView: view.frame(width: width, height: height)
            .coordinateSpace(name: "flayerLayoutProbe")
            .environment(\.flayerLayoutProbe) { id, rect in frames.value[id] = rect }
            .environment(\.flayerTextScale, 1)
            .environment(\.flayerHoverOverride, false)
            .environment(\.flayerAccessibility, .init(reduceMotion: true, reduceTransparency: reduceTransparency, increaseContrast: false))
            .environment(\.colorScheme, .light)
            .flayerHostedRoot())
        root.sizingOptions = []
        root.frame = CGRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(contentRect: root.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        window.isReleasedWhenClosed = false
        window.contentView = root
        defer { window.contentView = nil }
        settle(root)
        return try withExtendedLifetime(window) { try inspect(root) }
    }

    /// Flush dispatched layout work, without presenting the window, sleeping or repeating a test.
    private func settle(_ root: NSView) {
        root.layoutSubtreeIfNeeded()
        root.window?.displayIfNeeded()
        _ = RunLoop.main.run(mode: .default, before: .distantPast)
        root.layoutSubtreeIfNeeded()
    }

    @Test func realSeriesSectionsLeadWithEpisodesAndFilmKeepsTheOldGap() throws {
        for episodeCount in [3, 1] {
            var d = data(episodes: episodeCount, lines: 7)
            d.reasons = []
            let frames = Frames()
            let view = VodDetailBody(data: d, actions: .init(), reasons: VodLineReasonRules.model(for: d))
            try host(view, width: 1000, height: 1220, frames: frames) { _ in
                let lines = try #require(frames.value["vod.detail.lines"])
                let reasons = try #require(frames.value["vod.detail.reasons"])
                #expect(lines.height > 0 && reasons.height > 0)
                if episodeCount > 1 {
                    let episodes = try #require(frames.value["vod.detail.episodes"])
                    #expect(episodes.height > 0)
                    #expect(abs(lines.minY - episodes.maxY - FlayerMetrics.detailSectionGap) <= 1)
                    #expect(abs(reasons.minY - lines.maxY - FlayerMetrics.detailSectionGap) <= 1)
                } else {
                    #expect(frames.value["vod.detail.episodes"] == nil)
                    #expect(abs(reasons.minY - lines.maxY - FlayerSpace.sm) <= 1)
                }
                let section = try #require(VodDetailRules.lineSection(d, expanded: false))
                #expect(section.groups.flatMap(\.rows).count == 6 && section.hiddenCount == 1)
            }
        }
    }

    private func poster(_ rgb: (CGFloat, CGFloat, CGFloat), highlight: Bool = false) throws -> NSImage {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try #require(CGContext(data: nil, width: 240, height: 80, bitsPerComponent: 8, bytesPerRow: 0,
                                        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 240, height: 80))
        if highlight {
            ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
            ctx.fill(CGRect(x: 140, y: 0, width: 66, height: 80))
        }
        return NSImage(cgImage: try #require(ctx.makeImage()), size: NSSize(width: 240, height: 80))
    }

    private func ground(_ backdrop: NSImage?, reduced: Bool = false) throws -> NSBitmapImageRep {
        let renderer = ImageRenderer(content: VodDetailGround(backdrop: backdrop)
            .frame(width: 240, height: 80)
            .environment(\.flayerAccessibility, .init(reduceMotion: true, reduceTransparency: reduced, increaseContrast: false)))
        renderer.scale = 1
        return NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
    }

    private func color(_ rep: NSBitmapImageRep, _ x: Int, _ y: Int) throws -> NSColor {
        try #require(rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
    }

    private func luminance(_ c: NSColor) -> Double {
        func linear(_ value: Double) -> Double { value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(Double(c.redComponent)) + 0.7152 * linear(Double(c.greenComponent)) + 0.0722 * linear(Double(c.blueComponent))
    }

    @Test func gradedHeroActuallyPaintsTheHomeScrimAndReadableWhiteText() throws {
        let pictures: [(CGFloat, CGFloat, CGFloat)] = [(1, 1, 1), (1, 1, 0.70), (0, 0, 0)]
        for (index, rgb) in pictures.enumerated() {
            let fixture = VodDetailFixture(data: data(episodes: 1), poster: try poster(rgb))
            let backdrop = try #require(fixture.backdrop)
            let rep = try ground(backdrop)
            for x in stride(from: 2, to: 240, by: 3) {
                let p = try color(rep, x, 40)
                #expect(p.alphaComponent > 0.99)
                #expect(1.05 / (luminance(p) + 0.05) >= 4.5, "poster \(index), x \(x)")
            }
            if index < 2 {
                let left = try color(rep, 5, 40), brightStop = try color(rep, 172, 40)
                #expect(brightStop.redComponent > left.redComponent + 0.035, "the home scrim, not a uniform black panel")
                if index == 1 { #expect(brightStop.greenComponent > brightStop.blueComponent + 0.025) }
            }
            let solid = try ground(backdrop, reduced: true), noArt = try ground(nil)
            let p = try color(solid, 170, 40), same = try color(noArt, 170, 40)
            #expect(abs(luminance(p) - luminance(same)) < 0.002)
        }
    }

    @Test func mostlyDarkPosterCannotPutAWhiteHighlightBehindWhiteText() throws {
        let fixture = VodDetailFixture(data: data(episodes: 1), poster: try poster((0, 0, 0), highlight: true))
        let rep = try ground(try #require(fixture.backdrop))
        var peak = 0.0
        for x in stride(from: 2, to: 240, by: 2) { peak = max(peak, luminance(try color(rep, x, 40))) }
        #expect(peak > 0.03, "the source highlight is present, not replaced by black")
        #expect(1.05 / (peak + 0.05) >= 4.5)
    }

    @Test func vodHeroHighlightCeilingAndLightestScrimKeepSecondaryTextAtFourAndAHalfToOne() throws {
        func linear(_ value: Double) -> Double { value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4) }
        func secondaryContrast(overSrgb rgb: (Double, Double, Double)) -> Double {
            let alpha = FlayerPalette.textOpacity(.secondary, increasedContrast: false)
            let bgL = 0.2126 * linear(rgb.0) + 0.7152 * linear(rgb.1) + 0.0722 * linear(rgb.2)
            let fgR = alpha + (1 - alpha) * rgb.0
            let fgG = alpha + (1 - alpha) * rgb.1
            let fgB = alpha + (1 - alpha) * rgb.2
            let fgL = 0.2126 * linear(fgR) + 0.7152 * linear(fgG) + 0.0722 * linear(fgB)
            return (fgL + 0.05) / (bgL + 0.05)
        }
        // Worst-case bound: vodHeroHighlightCeiling behind the lightest stop of the shared hero scrim.
        let scrimOpacities = try FlayerPalette.OnImage.heroScrimStops.map { stop -> Double in
            Double(try #require(NSColor(stop.color).usingColorSpace(.sRGB)).alphaComponent)
        }
        let lightestScrim = try #require(scrimOpacities.min())
        #expect(lightestScrim > 0 && lightestScrim < 1)
        #expect(FlayerPalette.textOpacity(.secondary, increasedContrast: false) == FlayerPalette.OnImage.heroTextSecondaryOpacity)
        let worstChannel = FlayerMetrics.vodHeroHighlightCeiling * (1 - lightestScrim)
        let boundRatio = secondaryContrast(overSrgb: (worstChannel, worstChannel, worstChannel))
        #expect(boundRatio >= 4.5, "ceiling \(FlayerMetrics.vodHeroHighlightCeiling) × (1 - \(lightestScrim)) gives secondary text contrast \(boundRatio)")

        // Verify VodDetailPosterBackdrop enforces the highlight ceiling on every sRGB pixel of a white-highlight poster.
        let fixture = VodDetailFixture(data: data(episodes: 1), poster: try poster((0, 0, 0), highlight: true))
        let backdropCG = try #require(fixture.backdrop?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let sRGB = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        var bytes = [UInt8](repeating: 0, count: backdropCG.width * backdropCG.height * 4)
        let ctx = try #require(CGContext(data: &bytes, width: backdropCG.width, height: backdropCG.height,
                                         bitsPerComponent: 8, bytesPerRow: backdropCG.width * 4, space: sRGB,
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
        ctx.draw(backdropCG, in: CGRect(x: 0, y: 0, width: backdropCG.width, height: backdropCG.height))
        let ceilingByte = Int(FlayerMetrics.vodHeroHighlightCeiling * 255)
        var peakByte = 0
        for i in stride(from: 0, to: bytes.count, by: 4) {
            let channel = max(Int(bytes[i]), Int(bytes[i + 1]), Int(bytes[i + 2]))
            peakByte = max(peakByte, channel)
            #expect(channel <= ceilingByte, "backdrop sRGB byte \(channel) exceeds vodHeroHighlightCeiling byte \(ceilingByte)")
        }
        #expect(peakByte == ceilingByte, "white highlight should reach and clamp at vodHeroHighlightCeiling (\(peakByte) vs \(ceilingByte))")
    }

    @Test func playingAndTrackCapsulesAreDrawnInsideBothEpisodeButtonStates() throws {
        for selected in [false, true] {
            for progress in [0.25, 0.75] {
                let m = VodEpisodeModel(number: 5, text: "5", isNamed: false, isWatched: false, progress: progress,
                                        isTarget: selected, isEnabled: true, help: "", spokenLabel: "5", spokenValue: "", spokenHint: nil)
                let frames = Frames()
                try host(VodEpisodeButton(model: m, action: {}).frame(width: 100)
                    .flayerLayoutProbe("button"), width: 100, height: FlayerMetrics.vodEpisodeButtonHeight, frames: frames) { _ in
                    let button = try #require(frames.value["button"])
                    let track = try #require(frames.value["vod.episode.track.5"])
                    let played = try #require(frames.value["vod.episode.played.5"])
                    #expect(abs(track.minX - button.minX - 10) <= 0.5 && abs(button.maxX - track.maxX - 10) <= 0.5)
                    #expect(abs(button.maxY - track.maxY - 6) <= 0.5)
                    #expect(track.height == 2 && played.height == 2 && played.origin == track.origin)
                    #expect(abs(played.width - track.width * progress) <= 0.5)
                }
            }
        }
    }

    @Test func warningWordsAndActualDisabledRowKeepTheirExplanation() throws {
        var d = data(episodes: 3)
        let line = try #require(VodDetailRules.allSelections(d.title).first)
        d.probes[line] = .init(selection: line, playable: false, episodeCount: 3, failure: .timeout)
        let row = try #require(VodDetailRules.lineGroups(d).first?.rows.first)
        #expect(!row.isEnabled && row.state == .failed)
        let unavailable = VodUnavailableLineRow(row: row)
        #expect(unavailable.reason.contains(FL("超时")) && unavailable.spokenValue.contains(FL("超时")))
        let frames = Frames()
        try host(VodLinesSection(data: d, expanded: false, toggle: {}, actions: .init()),
                 width: 500, height: 240, frames: frames) { _ in
            let ink = try #require(frames.value["vod.unavailable.reason.\(unavailable.reason)"])
            #expect(ink.width > 0 && ink.height > 0)
        }
        let warning = FL("会卡")
        let text = "HD · " + warning
        let rich = VodDetailRules.attributedStatus(text, warnings: [warning])
        let run = try #require(rich.range(of: warning))
        #expect(rich[run].foregroundColor == FlayerPalette.warningText)
        let normal = try #require(rich.range(of: "HD"))
        #expect(rich[normal].foregroundColor == nil)
    }

    private func bitmap(_ root: NSView) throws -> NSBitmapImageRep {
        let rep = try #require(root.bitmapImageRepForCachingDisplay(in: root.bounds))
        root.cacheDisplay(in: root.bounds, to: rep)
        return rep
    }

    private func pixel(_ rep: NSBitmapImageRep, x: CGFloat, y: CGFloat) throws -> NSColor {
        try color(rep, Int(x * CGFloat(rep.pixelsWide) / rep.size.width),
                  Int(y * CGFloat(rep.pixelsHigh) / rep.size.height))
    }

    private func rgbDistance(_ a: NSColor, _ b: NSColor) -> CGFloat {
        max(abs(a.redComponent - b.redComponent), abs(a.greenComponent - b.greenComponent), abs(a.blueComponent - b.blueComponent))
    }

    private func nearestInk(_ ink: NSColor, in rect: CGRect, of rep: NSBitmapImageRep) throws -> CGFloat {
        let sx = CGFloat(rep.pixelsWide) / rep.size.width, sy = CGFloat(rep.pixelsHigh) / rep.size.height
        let left = max(0, Int(ceil(rect.minX * sx))), right = min(rep.pixelsWide, Int(ceil(rect.maxX * sx)))
        let top = max(0, Int(ceil(rect.minY * sy))), bottom = min(rep.pixelsHigh, Int(ceil(rect.maxY * sy)))
        try #require(left < right && top < bottom)
        var distance: CGFloat = 1
        for y in top..<bottom {
            for x in left..<right { distance = min(distance, rgbDistance(try color(rep, x, y), ink)) }
        }
        return distance
    }

    @Test func chosenFailedLineDrawsTheSameSelectedPlateAndPadsTheWrappedReason() throws {
        var d = data(episodes: 3, lines: 2)
        let selections = VodDetailRules.allSelections(d.title)
        let selected = try #require(selections.first), other = try #require(selections.last)
        try #require(selected != other)
        d.manual = selected
        d.probes[selected] = .init(selection: selected, playable: false, episodeCount: 3, failure: .notVideo)
        d.probes[other] = .init(selection: other, playable: false, episodeCount: 3, failure: .unreachable)
        let rows = VodDetailRules.lineGroups(d).flatMap(\.rows)
        let selectedRow = try #require(rows.first { $0.selection == selected && $0.isSelected && !$0.isEnabled })
        let otherRow = try #require(rows.first { $0.selection == other && !$0.isSelected && !$0.isEnabled })
        let reason = VodUnavailableLineRow(row: selectedRow).reason
        let frames = Frames()
        let view = VStack {
            VodLinesSection(data: d, expanded: false, toggle: {}, actions: .init())
            FlayerRow(title: selectedRow.title, subtitle: selectedRow.subtitle, symbol: "network", isSelected: true) {}
                .flayerLayoutProbe("reference.selected")
        }
        .background(Color.white)
        try host(view, width: 150, height: 330, frames: frames) { root in
            let row = try #require(frames.value["vod.line.row.\(selectedRow.id)"])
            let unselected = try #require(frames.value["vod.line.row.\(otherRow.id)"])
            let available = try #require(frames.value["reference.selected"])
            let explanation = try #require(frames.value["vod.unavailable.reason.\(reason)"])
            #expect(explanation.height > FlayerSpace.xl, "the fixture exercises a wrapped reason")
            #expect(row.maxY - explanation.maxY >= FlayerSpace.xxs - 0.5)
            let rep = try bitmap(root)
            @MainActor func plate(_ rect: CGRect) throws -> NSColor { try pixel(rep, x: rect.minX + FlayerSpace.xs, y: rect.midY) }
            let selectedPaint = try plate(row), unselectedPaint = try plate(unselected), availablePaint = try plate(available)
            #expect(rgbDistance(selectedPaint, availablePaint) < 0.025)
            #expect(rgbDistance(selectedPaint, unselectedPaint) > 0.045)
        }
    }

    @Test func expandedReasonsDrawNeutralChosenBadgeAndWarningTextNotGlyphColour() throws {
        var d = data(episodes: 3, lines: 2)
        let selections = VodDetailRules.allSelections(d.title)
        let chosen = try #require(selections.first), excluded = try #require(selections.last)
        try #require(chosen != excluded)
        d.reasons = [
            .init(sourceID: chosen.sourceID, line: chosen, eligible: true, reason: .chosen, rank: 1, rankScorePercent: 100,
                  healthPercent: 100, resolutionHeight: 1080, bitrate: nil, episodeCount: 3, fluencyBand: nil),
            .init(sourceID: excluded.sourceID, line: excluded, eligible: false, reason: .notVideo, rank: nil, rankScorePercent: 0,
                  healthPercent: 0, resolutionHeight: nil, bitrate: nil, episodeCount: 0, fluencyBand: nil),
        ]
        let model = try #require(VodLineReasonRules.model(for: d))
        let ranked = try #require(model.ranked.first), rejected = try #require(model.excluded.first)
        let frames = Frames()
        let view = VStack {
            VodLineReasonsSection(model: model, expanded: true, toggle: {})
            HStack {
                FlayerBadge(text: ranked.reason, tone: .neutral).flayerLayoutProbe("reference.neutral")
                FlayerBadge(text: ranked.reason, tone: .info).flayerLayoutProbe("reference.info")
                Rectangle().fill(FlayerPalette.warningText).frame(width: 12, height: 12).flayerLayoutProbe("reference.warningText")
                Rectangle().fill(FlayerPalette.warning).frame(width: 12, height: 12).flayerLayoutProbe("reference.warning")
            }
            .padding(FlayerSpace.xs)
            .background(FlayerPalette.quietFill)
        }
        .background(Color.white)
        try host(view, width: 650, height: 340, frames: frames) { root in
            let badge = try #require(frames.value["vod.line.reason.badge.\(ranked.id)"])
            let warning = try #require(frames.value["vod.line.reason.warning.\(rejected.id)"])
            let rep = try bitmap(root)
            @MainActor func badgeFill(_ rect: CGRect) throws -> NSColor {
                // Sample inside the capsule but away from the text and the stroke.
                try pixel(rep, x: rect.minX + FlayerSpace.xs, y: rect.midY)
            }
            let neutral = try badgeFill(#require(frames.value["reference.neutral"]))
            let info = try badgeFill(#require(frames.value["reference.info"]))
            let chosen = try badgeFill(badge)
            #expect(rgbDistance(chosen, neutral) < 0.025)
            #expect(rgbDistance(chosen, info) > 0.045)
            @MainActor func swatch(_ id: String) throws -> NSColor {
                let rect = try #require(frames.value[id])
                return try pixel(rep, x: rect.midX, y: rect.midY)
            }
            let textDistance = try nearestInk(swatch("reference.warningText"), in: warning, of: rep)
            let glyphDistance = try nearestInk(swatch("reference.warning"), in: warning, of: rep)
            #expect(textDistance < 0.075 && textDistance + 0.04 < glyphDistance,
                    "the excluded line paints the text token, not the similarly coloured glyph token")
        }
    }

    @Test func playableLinePaintsContrastSafeSubtitleWarnings() throws {
        var d = data(episodes: 3)
        let line = try #require(VodDetailRules.allSelections(d.title).first)
        d.probes[line] = .init(selection: line, playable: true, episodeCount: 1)
        let row = try #require(VodDetailRules.lineGroups(d).first?.rows.first)
        #expect(row.isEnabled && row.state == .warning && row.warnings.count == 1)
        let frames = Frames()
        let view = VStack {
            VodLinesSection(data: d, expanded: false, toggle: {}, actions: .init())
            Rectangle().fill(FlayerPalette.warningText).frame(width: 12, height: 12).flayerLayoutProbe("reference.warningText")
            Rectangle().fill(FlayerPalette.warning).frame(width: 12, height: 12).flayerLayoutProbe("reference.warning")
        }
        .background(Color.white)
        try host(view, width: 500, height: 250, frames: frames) { root in
            let rep = try bitmap(root)
            let line = try #require(frames.value["vod.line.row.\(row.id)"])
            @MainActor func distance(_ id: String) throws -> CGFloat {
                let rect = try #require(frames.value[id])
                return try nearestInk(pixel(rep, x: rect.midX, y: rect.midY), in: line, of: rep)
            }
            let textDistance = try distance("reference.warningText"), glyphDistance = try distance("reference.warning")
            #expect(textDistance < 0.075 && textDistance + 0.04 < glyphDistance,
                    "the attributed warning is visible in the actual row, not only in the rule's return value")
        }
    }

    @Test func renderedHealthBadgeHasTwoDistinctGlyphsAndItsOriginalSpokenFacts() throws {
        let time = Date(timeIntervalSinceReferenceDate: 500_000)
        for (failures, percent) in [(0, 14), (1, 96)] {
            let model = VodSourceHealthModel(state: .record(percent: percent, consecutiveFailures: failures,
                                                             lastFailure: nil, lastFailureAt: nil), playback: .openFailure)
            let frames = Frames()
            try host(VodSourceHealthBadge(model: model, now: time), width: 450, height: 50, frames: frames) { _ in
                let symbol = failures == 0 ? "waveform.path.ecg" : "exclamationmark.triangle.fill"
                let rate = try #require(frames.value["vod.health.mark.\(symbol)"])
                let failure = try #require(frames.value["vod.health.mark.exclamationmark.circle"])
                #expect(rate.width > 0 && failure.width > 0 && rate.maxX < failure.minX)
            }
            #expect(VodSourceHealthRules.spoken(model, now: time) == [FL("成功率 \(percent)%"), FL("播放失败")].joined(separator: " · "))
        }
    }

    @Test func realHeaderGroundIsIndependentOfTheStickyTitleAndPlayButton() throws {
        let f = try PlayerChromeFixture()
        try PlayerChromeFixture.withIsolatedRender(root: f.folder) {
            let d = data(episodes: 3)
            let layer = VodDetailLayer(session: f.session, layout: HomeLayout.frame(windowWidth: 1000), page: .vod, selectPage: { _ in })
            let topInset: CGFloat = 12
            for (offset, hasGround) in [(-12.0, false), (-11.0, false), (-10.75, true)] {
                let scrolled = HomeLayout.isScrolled(contentOffsetY: offset, topInset: topInset)
                let early = layer.topRow(data: d, header: .init(scrolled: scrolled, heroButtonsOffscreen: false), actions: .init())
                let bar = try #require(early.detail)
                #expect(early.scrolled == hasGround && bar.stickyTitle == nil && bar.play == nil)
                let sticky = layer.topRow(data: d, header: .init(scrolled: scrolled, heroButtonsOffscreen: true), actions: .init())
                #expect(sticky.scrolled && sticky.detail?.stickyTitle == d.title.title && sticky.detail?.play != nil)
            }
            #expect(!f.session.hasVodLoaded)
        }
    }

    @Test func realDetailScrollPublishesEarlyMotionWithoutHidingHeroActions() throws {
        let f = try PlayerChromeFixture()
        try PlayerChromeFixture.withIsolatedRender(root: f.folder) {
            let d = data(episodes: 24, lines: 7)
            let offer = try #require(d.title.offers.first)
            try #require(offer.detailLoaded && !d.title.needsDetailLoad && d.title.posterURL == nil)
            f.prefs.value.vodSources = [offer.source]
            let store = f.session.vod
            store.openDetail(for: d.title, autoProbe: false)
            defer { store.closeDetail() }
            try #require(store.selectedTitle?.offers.count == 1)

            // Host the *live* title layer: a snapshot takes its header flags from the fixture
            // and would never exercise the callbacks from the body into the live top row.
            let layout = HomeLayout.frame(windowWidth: 1200)
            try #require(!layout.compactTopRow)
            let layer = VodDetailLayer(session: f.session, layout: layout, page: .vod, selectPage: { _ in })
                .background(Color(red: 0.13, green: 0.31, blue: 0.54))
            let frames = Frames()
            try host(layer, width: layout.contentWidth, height: 310, frames: frames, reduceTransparency: true) { root in
                func scrollView(_ view: NSView) -> NSScrollView? {
                    if let scroll = view as? NSScrollView { return scroll }
                    return view.subviews.lazy.compactMap { scrollView($0) }.first
                }
                let scroll = try #require(scrollView(root))
                let doc = try #require(scroll.documentView)
                let clip = scroll.contentView
                try #require(doc.bounds.height > clip.bounds.height + 12)
                let top = clip.bounds.origin
                let sign: CGFloat = doc.isFlipped ? 1 : -1
                let groundKey = "home.top.ground", playKey = "home.top.play"
                let back = try #require(frames.value["home.top.back"])
                let search = try #require(frames.value["home.top.searchIcon"])
                let barY = back.midY
                let marginSampleX: CGFloat = 4
                let darkInk = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
                // The detail row puts the sticky title after the back button. Observe raster ink there, not a copy of its flags.
                let titleStart = back.maxX + RoomMetrics.topBarGap + 1
                let titleEnd = min(search.minX - 4, titleStart + 110)
                try #require(titleEnd - titleStart > 50)
                let titleSlot = CGRect(x: titleStart, y: back.minY, width: titleEnd - titleStart, height: back.height)

                let atRest = try pixel(bitmap(root), x: marginSampleX, y: barY)
                #expect(frames.value[groundKey] == nil && frames.value[playKey] == nil)
                #expect(atRest.blueComponent > atRest.redComponent + 0.25, "no ground covers the test backing at rest")

                clip.scroll(to: .init(x: top.x, y: top.y + sign * 8))
                scroll.reflectScrolledClipView(clip)
                settle(root) // Dispatch the native callback, then lay out the updated live sibling.
                #expect(abs(clip.bounds.minY - top.y - sign * 8) <= 0.5)
                let ground = try #require(frames.value[groundKey], "The actual chrome never received the early scroll")
                #expect(ground.width > layout.contentWidth - 1 && ground.minY <= barY && ground.maxY >= barY)
                let earlyImage = try bitmap(root)
                let groundInk = try pixel(earlyImage, x: marginSampleX, y: barY)
                #expect(rgbDistance(groundInk, atRest) < 0.025, "The top row has no ground of its own, also not under Reduce Transparency")
                #expect(frames.value[playKey] == nil, "The hero's play button is still on screen at 8 pt")
                let earlyTitle = try nearestInk(darkInk, in: titleSlot, of: earlyImage)
                #expect(earlyTitle > 0.55, "The title slot must be blank at 8 pt")

                // The same raster witness must actually see ink when the hero is far above the row.
                let bottom = doc.isFlipped
                    ? doc.bounds.maxY - scroll.documentVisibleRect.height + scroll.contentInsets.bottom : doc.bounds.minY
                clip.scroll(to: .init(x: top.x, y: bottom))
                scroll.reflectScrolledClipView(clip)
                settle(root)
                let stickyPlay = try #require(frames.value[playKey])
                #expect(stickyPlay.width > 0)
                let stickyTitle = try nearestInk(darkInk, in: titleSlot, of: bitmap(root))
                #expect(stickyTitle < earlyTitle - 0.30, "The late scroll paints the title in the same slot")

                clip.scroll(to: top)
                scroll.reflectScrolledClipView(clip)
                settle(root)
                let restored = try pixel(bitmap(root), x: marginSampleX, y: barY)
                #expect(rgbDistance(restored, atRest) < 0.025, "The ground is gone again at rest")
            }
        }
    }

    @Test func lineSectionArrowOrderIncludesFindMoreSourcesRowWhenAvailable() throws {
        var d = data(episodes: 3, lines: 2)
        d.otherEnabledSourceCount = 2
        try #require(VodDetailRules.canFindMoreSources(d))
        let section = try #require(VodDetailRules.lineSection(d, expanded: false))
        let order = VodLinesSection.focusOrder(section, data: d)
        let last = try #require(order.last)
        #expect(last.id == VodLinesSection.findMoreRowID && last.enabled)
        let previous = order.count - 2
        let down = VodFocusMove.target(from: previous, arrow: .down, count: order.count, columns: 1, isEnabled: { order[$0].enabled })
        #expect(down == order.count - 1)
        let up = VodFocusMove.target(from: order.count - 1, arrow: .up, count: order.count, columns: 1, isEnabled: { order[$0].enabled })
        #expect(up == previous)

        d.isFindingMoreSources = true
        let busyOrder = VodLinesSection.focusOrder(section, data: d)
        #expect(busyOrder.last?.id == VodLinesSection.findMoreRowID && busyOrder.last?.enabled == false)

        d.isFindingMoreSources = false
        d.otherEnabledSourceCount = 0
        #expect(!VodDetailRules.canFindMoreSources(d))
        #expect(!VodLinesSection.focusOrder(section, data: d).contains { $0.id == VodLinesSection.findMoreRowID })
    }
}
