import AppKit
import SwiftUI
import Testing
@testable import Flayer

/// The shared fitting pieces of the design system (rules G1-G6 of the layout spec) and the text bugs T1-T4.
@MainActor
@Suite("Flayer fitting and text bugs")
struct FlayerFittingTests {
    private let font = NSFont.systemFont(ofSize: 14)

    // MARK: Measuring

    @Test func textWidthIsMeasuredWithTheRealFont() {
        let short = FlayerFit.textWidth("Netz", font: font)
        let long = FlayerFit.textWidth("Untertitelübersetzung", font: font)
        #expect(short > 0 && long > short)
        #expect(FlayerFit.textWidth("", font: font) == 0)
        // CJK falls back to a CJK face and is measured, not counted as zero.
        #expect(FlayerFit.textWidth("字幕翻译与转写", font: font) > 7 * 10)
        // A bigger point size is wider.
        #expect(FlayerFit.textWidth("Netzwerk", font: NSFont.systemFont(ofSize: 20)) > FlayerFit.textWidth("Netzwerk", font: font))
    }

    @Test func fontFollowsTheTypeStyleAndTheTextScale() {
        #expect(FlayerFit.nsFont(.rowLabel).pointSize == 14)
        #expect(FlayerFit.nsFont(.caption).pointSize == 11)
        #expect(FlayerFit.nsFont(.rowLabel, scale: 1.3).pointSize == FlayerTextStyle.scaledSize(14, scale: 1.3))
        let semibold = FlayerFit.textWidth("Wiedergabeliste und Mediathek", font: FlayerFit.nsFont(.rowLabel, emphasized: true))
        let regular = FlayerFit.textWidth("Wiedergabeliste und Mediathek", font: FlayerFit.nsFont(.rowLabel))
        #expect(semibold >= regular)
    }

    @Test func unbreakableWidthIsTheWidestWordAndForCJKOneCharacter() {
        let word = FlayerFit.widestUnbreakable(in: "Untertitel übersetzung Netz", font: font)
        #expect(word == FlayerFit.textWidth("übersetzung", font: font))
        // German compound: the whole word cannot be broken.
        #expect(FlayerFit.widestUnbreakable(in: "Untertitelübersetzung", font: font) == FlayerFit.textWidth("Untertitelübersetzung", font: font))
        // CJK may wrap anywhere: a character, not the text.
        let cjk = FlayerFit.widestUnbreakable(in: "字幕翻译与转写设置", font: font)
        #expect(cjk > 0 && cjk < FlayerFit.textWidth("字幕翻译", font: font))
        #expect(FlayerFit.widestUnbreakable(in: "", font: font) == 0)
    }

    @Test func lineCountWrapsAtWordBoundaries() {
        let text = "Wiedergabeliste und Mediathek"
        let full = FlayerFit.textWidth(text, font: font)
        #expect(FlayerFit.lineCount(text, font: font, width: full + 4) == 1)
        #expect(FlayerFit.lineCount(text, font: font, width: full * 0.7) == 2)
    }

    // MARK: Label column (G1)

    @Test func labelColumnIsTheWidestLabelUpToTheCap() {
        let labels = ["Quelle", "Videocodec", "Bildwiederholfrequenz"]
        let widest = FlayerFit.textWidth("Bildwiederholfrequenz", font: font)
        #expect(FlayerFit.labelColumnWidth(labels: labels, font: font, cap: 1000) == widest)
        let capped = FlayerFit.labelColumnWidth(labels: labels, font: font, cap: widest - 20)
        #expect(capped == widest, "The widest word is the floor: a compound is not broken to meet the cap")
        let withSpaces = ["Frame rate of the video", "Codec"]
        let cap: CGFloat = 80
        let column = FlayerFit.labelColumnWidth(labels: withSpaces, font: font, cap: cap)
        #expect(column >= cap && column < FlayerFit.textWidth("Frame rate of the video", font: font),
                "A label with spaces wraps at the cap (its widest word fits there)")
        #expect(FlayerFit.labelColumnWidth(labels: [], font: font, cap: 100) == 0)
    }

    @Test func labelColumnOfTheGridUsesFloorShareAndWidest() {
        #expect(FlayerLabelValueLayout.labelColumn(widest: 90, total: 400, floor: 0, share: 0.5) == 90)
        #expect(FlayerLabelValueLayout.labelColumn(widest: 300, total: 400, floor: 0, share: 0.5) == 200)
        #expect(FlayerLabelValueLayout.labelColumn(widest: 300, total: 400, floor: 230, share: 0.5) == 230)
    }

    @Test func labelValueGridSizesItsLabelColumnToTheWidestLabel() {
        let grid = FlayerLabelValueGrid(rows: [("Codec", "H.264"), ("Bildwiederholfrequenz", "23,976 fps")], style: .cardCaption)
            .frame(width: 400, alignment: .topLeading)
        let host = NSHostingView(rootView: grid)
        host.frame = NSRect(x: 0, y: 0, width: 400, height: 200)
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        #expect(size.width == 400)
        // One line each: two rows of one cardCaption line plus the gap, not a column of broken words.
        let oneLine = ceil(FlayerFit.nsFont(.cardCaption).ascender - FlayerFit.nsFont(.cardCaption).descender)
        #expect(size.height < oneLine * 3 && size.height >= oneLine * 2)
    }

    // MARK: Sidebar (G6)

    @Test func sidebarWidthFollowsTheWidestEntryWithinMinimumAndMaximum() {
        let sidebarFont = FlayerFit.nsFont(.rowLabel, emphasized: true)
        let chrome: CGFloat = 12 * 2 + 20 + 10
        let german = ["Allgemein", "Wiedergabe", "Untertitelübersetzung", "Bildschirmfotos und Aufnahme"]
        let width = FlayerFit.sidebarWidth(labels: german, font: sidebarFont, minimum: 200, maximum: 280, chrome: chrome)
        let widest = ceil(FlayerFit.textWidth("Bildschirmfotos und Aufnahme", font: sidebarFont) + chrome)
        #expect(width == min(max(widest, 200), 280))
        // Short Chinese entries keep today's width.
        #expect(FlayerFit.sidebarWidth(labels: ["通用", "播放", "字幕"], font: sidebarFont, minimum: 220, maximum: 280, chrome: chrome) == 220)
        // A very long Russian entry stops at the maximum; it wraps instead of widening the sidebar.
        let russian = ["Перевод субтитров и транскрибирование речи в текст для воспроизведения"]
        #expect(FlayerFit.sidebarWidth(labels: russian, font: sidebarFont, minimum: 220, maximum: 280, chrome: chrome) == 280)
        // Mid-range: exactly the text and the chrome, rounded up.
        let mid = FlayerFit.sidebarWidth(labels: ["Wiedergabeliste"], font: sidebarFont, minimum: 100, maximum: 400, chrome: chrome)
        #expect(mid == ceil(FlayerFit.textWidth("Wiedergabeliste", font: sidebarFont) + chrome))
        // The widest entry decides, not the first or the longest in characters.
        let narrowLong = FlayerFit.sidebarWidth(labels: ["iiiiiiiiiiiiiiiiiiii", "WWWWWWWWWW"], font: sidebarFont, minimum: 0, maximum: 1000, chrome: 0)
        #expect(narrowLong == max(FlayerFit.textWidth("iiiiiiiiiiiiiiiiiiii", font: sidebarFont), FlayerFit.textWidth("WWWWWWWWWW", font: sidebarFont)))
        // A maximum below the minimum never shrinks below the minimum; no entries give the minimum.
        #expect(FlayerFit.sidebarWidth(labels: ["x"], font: sidebarFont, minimum: 220, maximum: 100, chrome: 0) == 220)
        #expect(FlayerFit.sidebarWidth(labels: [], font: sidebarFont, minimum: 200, maximum: 280, chrome: chrome) == 200)
        #expect(FlayerFit.SidebarMaximum.settings == 300 && FlayerFit.SidebarMaximum.home == 264
                && FlayerFit.SidebarMaximum.drives == 280 && FlayerFit.SidebarMaximum.quickSearchCategories == 200)
    }

    @Test func aSidebarEntryTooLongForTheMaximumTakesASecondLine() {
        let sidebarFont = FlayerFit.nsFont(.rowLabel)
        let text = "Перевод субтитров и транскрибирование речи"
        #expect(FlayerFit.lineCount(text, font: sidebarFont, width: 200) >= 2)
        #expect(FlayerFit.lineCount("Общие", font: sidebarFont, width: 200) == 1)
    }

    // MARK: Segmented (G3)

    @Test func segmentsFitDecisionUsesTheMeasuredNaturalWidth() {
        let short = ["Auto", "An", "Aus"]
        let long = ["Automatisch wählen", "Immer eingeschaltet", "Dauerhaft ausgeschaltet"]
        let shortWidth = FlayerFit.segmentedNaturalWidth(titles: short)
        let longWidth = FlayerFit.segmentedNaturalWidth(titles: long)
        #expect(shortWidth < longWidth)
        #expect(FlayerFit.segmentsFit(titles: short, available: 300))
        #expect(!FlayerFit.segmentsFit(titles: long, available: 240))
        #expect(FlayerFit.segmentsFit(titles: long, available: longWidth))
        #expect(!FlayerFit.segmentsFit(titles: long, available: longWidth - 1))
        // CJK titles are short; compact segments with a symbol drop the title.
        #expect(FlayerFit.segmentsFit(titles: ["仅译文", "双语"], available: 200))
        let compact = FlayerFit.segmentedNaturalWidth(titles: long, symbols: ["a", "b", "c"], compact: true)
        #expect(compact < longWidth)
        // A larger interface text size needs more room.
        #expect(FlayerFit.segmentedNaturalWidth(titles: long, scale: 1.3) > longWidth)
    }

    /// The number of segmented controls in the hosted view, and the width it takes. A menu picker is drawn by SwiftUI itself (no
    /// AppKit control in the tree), so "no segmented control" is how the pop-up menu form shows.
    private func controls<V: View>(in view: V, width: CGFloat) -> (segmented: Int, width: CGFloat) {
        let host = NSHostingView(rootView: view.frame(width: width))
        host.frame = NSRect(x: 0, y: 0, width: width, height: 120)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        func count(_ view: NSView, _ kind: String) -> Int {
            (String(describing: type(of: view)).contains(kind) ? 1 : 0) + view.subviews.reduce(0) { $0 + count($1, kind) }
        }
        return (count(host, "SegmentedControl"), host.fittingSize.width)
    }

    @Test func aSegmentedPickerBecomesAMenuWhenItsSegmentsDoNotFit() {
        let items: [(Int, String)] = [(0, "Automatisch wählen"), (1, "Immer eingeschaltet"), (2, "Dauerhaft ausgeschaltet")]
        let picker = FlayerFittingPicker(label: "Modus", selection: .constant(0), items: items)
        let wide = controls(in: picker, width: 700)
        let narrow = controls(in: picker, width: 200)
        #expect(wide.segmented >= 1)
        #expect(narrow.segmented == 0 && narrow.width > 0 && narrow.width <= 200, "The menu form is one control inside the row")
    }

    /// The roles in the accessibility tree of a hosted view, in order.
    private func roles(_ element: Any, depth: Int = 0) -> [String] {
        guard depth < 12, let accessible = element as? NSAccessibilityProtocol else { return [] }
        var result: [String] = []
        if let role = accessible.accessibilityRole() { result.append(role.rawValue) }
        for child in accessible.accessibilityChildren() ?? [] { result += roles(child, depth: depth + 1) }
        return result
    }

    @Test func aFlayerSegmentedControlBecomesAMenuWhenItsSegmentsDoNotFit() {
        let items = [FlayerSegmentItem(value: 0, title: "Automatisch wählen"), FlayerSegmentItem(value: 1, title: "Immer eingeschaltet"),
                     FlayerSegmentItem(value: 2, title: "Dauerhaft ausgeschaltet")]
        func host(width: CGFloat) -> NSHostingView<some View> {
            let control = FlayerFittingSegmented(label: "Modus", selection: .constant(0), items: items)
            let host = NSHostingView(rootView: control.frame(width: width, alignment: .topLeading))
            host.frame = NSRect(x: 0, y: 0, width: width, height: 200)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            return host
        }
        let natural = FlayerFit.segmentedNaturalWidth(titles: items.map(\.title))
        let plate = FlayerMetrics.segmentedHeight + FlayerSpace.xxs * 2
        // At every width, near the threshold included, the control is one line high: a title never wraps.
        for width in [natural + 400, natural + 40, natural, natural - 1, natural - 30, 150] {
            let size = host(width: width).fittingSize
            #expect(abs(size.height - plate) < 1, "width \(width): \(size)")
        }
        if let directory = ProcessInfo.processInfo.environment["FLAYER_FITTING_PICTURES"] {
            func picture(_ name: String, width: CGFloat) {
                let content = VStack(alignment: .leading, spacing: 8) {
                    FlayerFittingSegmented(label: "Modus", selection: .constant(1), items: items)
                }.frame(width: width).padding(12).background(Color.white).environment(\.colorScheme, .light)
                let renderer = ImageRenderer(content: content)
                renderer.scale = 2
                if let image = renderer.nsImage, let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
                   let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name))
                }
            }
            picture("segmented-wide.png", width: natural + 40)
            picture("segmented-narrow.png", width: natural - 120)
        }
    }

    // MARK: Round 2: choice rows, pop-up form, groups, hints, paths (D2, D3, D5, D6, D14)

    /// Hosts a view in a window of `width` points with a white background, lets the layout and the preference state settle, and
    /// returns the host.
    private func settled<V: View>(_ view: V, width: CGFloat, height: CGFloat = 300) -> NSHostingView<AnyView> {
        let host = NSHostingView(rootView: AnyView(view.frame(width: width, alignment: .topLeading).background(Color.white)
            .environment(\.colorScheme, .light)))
        host.frame = NSRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        for _ in 0..<6 {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        }
        host.layoutSubtreeIfNeeded()
        return host
    }

    private func bitmap(_ host: NSView) -> NSBitmapImageRep? {
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
        host.cacheDisplay(in: host.bounds, to: rep)
        return rep
    }

    /// Whether the pixel at (x, y from the top) is not white.
    private func inked(_ rep: NSBitmapImageRep, x: Int, y: Int) -> Bool {
        let scale = CGFloat(rep.pixelsWide) / CGFloat(rep.size.width)
        guard let color = rep.colorAt(x: Int(CGFloat(x) * scale), y: Int(CGFloat(y) * scale))?.usingColorSpace(.sRGB) else { return false }
        return color.redComponent < 0.99 || color.greenComponent < 0.99 || color.blueComponent < 0.99
    }

    private let sizeItems = [FlayerSegmentItem(value: 0, title: "Klein"), FlayerSegmentItem(value: 1, title: "Standard"),
                             FlayerSegmentItem(value: 2, title: "Groß"), FlayerSegmentItem(value: 3, title: "Sehr groß")]

    @Test func theChoiceStepsAreTriedInTheOrderOfRuleD2() {
        // Segmented on the row, then the pop-up on the row, then stacked: a later step only when the earlier one does not fit.
        func step(_ available: CGFloat) -> FlayerFit.ChoiceStep {
            FlayerFit.choiceStep(labelWidth: 100, segmentedWidth: 300, popupWidth: 120, spacing: 12, available: available)
        }
        #expect(step(412) == .segmented)
        #expect(step(411) == .popupOnRow, "Only the segmented form was too wide: the pop-up stays on the label's row")
        #expect(step(232) == .popupOnRow)
        #expect(step(231) == .stacked)
        #expect(step(0) == .stacked)
    }

    @Test func aContentSizedPopupIsAsWideAsItsWidestItemWhateverIsSelected() {
        let titles = ["Klein", "Standard", "Sehr groß und deutlich lesbar"]
        let width = FlayerFit.popupNaturalWidth(titles: titles)
        let widest = FlayerFit.textWidth("Sehr groß und deutlich lesbar", font: FlayerFit.nsFont(.rowLabel))
        #expect(width > widest + FlayerSpace.md * 2)
        #expect(FlayerFit.popupNaturalWidth(titles: ["Klein"]) < width)
        #expect(FlayerFit.popupNaturalWidth(titles: titles, scale: 1.3) > width)
        #expect(FlayerFit.popupNaturalWidth(titles: []) > 0)
    }

    @Test func theFullWidthPopupTakesTheFrameAndHeightOfTheSegmentedTrack() {
        let popup = FlayerSegmentPopup(label: "Modus", selection: .constant(1), items: sizeItems.map { ($0.value, $0.title) })
        let host = settled(popup, width: 360)
        #expect(abs(host.fittingSize.height - FlayerFit.segmentedTrackHeight) < 1, "\(host.fittingSize)")
        let rep = bitmap(host)
        #expect(rep != nil)
        if let rep {
            let middle = Int(FlayerFit.segmentedTrackHeight / 2)
            #expect(inked(rep, x: 8, y: middle) && inked(rep, x: 352, y: middle), "The capsule runs from edge to edge of its column")
        }
        let compact = settled(FlayerSegmentPopup(label: "Modus", selection: .constant(1), items: sizeItems.map { ($0.value, $0.title) }, form: .compact),
                              width: 360)
        if let rep = bitmap(compact) {
            let middle = Int(FlayerFit.segmentedTrackHeight / 2)
            #expect(inked(rep, x: 8, y: middle) && !inked(rep, x: 352, y: middle), "The compact form is content-sized")
        }
    }

    @Test func theFittingSegmentedControlsPopupIsTheFullWidthForm() {
        let long = [FlayerSegmentItem(value: 0, title: "Automatisch wählen"), FlayerSegmentItem(value: 1, title: "Immer eingeschaltet"),
                    FlayerSegmentItem(value: 2, title: "Dauerhaft ausgeschaltet")]
        let host = settled(FlayerFittingSegmented(label: "Modus", selection: .constant(0), items: long), width: 260)
        #expect(abs(host.fittingSize.height - FlayerFit.segmentedTrackHeight) < 1)
        if let rep = bitmap(host) {
            let middle = Int(FlayerFit.segmentedTrackHeight / 2)
            #expect(inked(rep, x: 252, y: middle), "Full width in its column, as the segmented form would have been")
        }
    }

    /// The height of a hosted choice row.
    private func choiceHeight(width: CGFloat, control: FlayerChoiceControl = .flayer, label: String = "Textgröße") -> CGFloat {
        let row = FlayerChoiceRow(title: label, selection: .constant(1), items: sizeItems, control: control)
        return settled(row, width: width).fittingSize.height
    }

    @Test func aChoiceRowFollowsTheOrderSegmentedPopupStacked() {
        let labelWidth = FlayerFit.textWidth("Textgröße", font: NSFont.systemFont(ofSize: 13))
        let segmented = FlayerFit.segmentedNaturalWidth(titles: sizeItems.map(\.title))
        let popup = FlayerFit.popupNaturalWidth(titles: sizeItems.map(\.title))
        #expect(segmented > popup)
        let track = FlayerFit.segmentedTrackHeight
        // Wide: the segmented control on the label's row, one track high.
        #expect(abs(choiceHeight(width: labelWidth + 60 + segmented + 40) - track) < 2)
        // Between the two widths the pop-up stays on the label's row: the same height, not a stacked row.
        let between = choiceHeight(width: labelWidth + 60 + (segmented + popup) / 2)
        #expect(between < track + 4, "A pop-up fits on the row, so the row is not stacked (\(between))")
        // Narrower than label and pop-up: label above, pop-up below at full width.
        let narrow = choiceHeight(width: popup + 20)
        #expect(narrow > track + 12, "Stacked: the label is on its own line (\(narrow))")
    }

    @Test func aStackedChoiceRowKeepsTheControlAtFullWidth() {
        let popup = FlayerFit.popupNaturalWidth(titles: sizeItems.map(\.title))
        let host = settled(FlayerChoiceRow(title: "Textgröße", selection: .constant(1), items: sizeItems), width: popup + 20, height: 120)
        guard let rep = bitmap(host) else { Issue.record("no bitmap"); return }
        let lower = Int(host.fittingSize.height) - Int(FlayerFit.segmentedTrackHeight / 2)
        #expect(inked(rep, x: 8, y: lower) && inked(rep, x: Int(popup) + 12, y: lower), "The pop-up spans the row: \(host.fittingSize)")
    }

    @Test func theSystemFamilyFollowsTheSameOrder() {
        let labelWidth = FlayerFit.textWidth("Textgröße", font: NSFont.systemFont(ofSize: 13))
        let wide = choiceHeight(width: 900, control: .system)
        #expect(wide < 40)
        let narrow = choiceHeight(width: labelWidth + 30, control: .system)
        #expect(narrow > wide + 12)
    }

    @Test func rowsOfAGroupStackTogether() {
        func heights(first: String, width: CGFloat) -> (CGFloat, CGFloat) {
            let group = FlayerArrangementGroup {
                VStack(spacing: 0) {
                    FlayerAdaptiveRow(minimumControlWidth: 150) { Text(first).font(.system(size: 13)) } control: { Color.gray.frame(height: 22) }
                        .accessibilityIdentifier("first")
                    FlayerAdaptiveRow(minimumControlWidth: 150) { Text("Token").font(.system(size: 13)) } control: { Color.gray.frame(height: 22) }
                        .accessibilityIdentifier("second")
                }
            }
            let host = settled(group, width: width)
            let total = host.fittingSize.height
            // Alone, the short row is one line high; stacked it is label and control.
            let alone = settled(FlayerAdaptiveRow(minimumControlWidth: 150) { Text("Token").font(.system(size: 13)) } control: { Color.gray.frame(height: 22) },
                                width: width).fittingSize.height
            return (total, alone)
        }
        let long = "Adresse des Übersetzungsdienstes im lokalen Netzwerk"
        let labelWidth = FlayerFit.textWidth(long, font: NSFont.systemFont(ofSize: 13))
        let fits = heights(first: long, width: labelWidth + 12 + 150 + 30)
        #expect(fits.0 < fits.1 * 2 + 4, "Both rows fit: both inline (\(fits))")
        let tight = heights(first: long, width: labelWidth - 20)
        // The long row must stack, so the short one stacks with it: two stacked rows are taller than one stacked row plus one inline.
        #expect(tight.0 > fits.0 + 30, "One row cannot fit, so both are stacked (\(tight), \(fits))")
        #expect(tight.0 >= (22 + 4 + 15) * 2, "The short row is stacked too although it would have fitted alone (\(tight))")
    }

    @Test func aGroupOfOneRowAndARowOutsideAGroupDecideForThemselves() {
        func height(width: CGFloat) -> CGFloat {
            settled(FlayerAdaptiveRow(minimumControlWidth: 150) { Text("Token").font(.system(size: 13)) } control: { Color.gray.frame(height: 22) },
                    width: width).fittingSize.height
        }
        #expect(height(width: 400) < 30)
        #expect(height(width: 100) > 30)
    }

    @Test func aGroupStacksWhenAnyRowDoesNotFitAndIsInlineOtherwise() {
        #expect(FlayerFit.groupArrangement(fits: [true, true, true]) == .inline)
        #expect(FlayerFit.groupArrangement(fits: [true, false, true]) == .stacked)
        #expect(FlayerFit.groupArrangement(fits: [false]) == .stacked)
        #expect(FlayerFit.groupArrangement(fits: []) == .inline)
    }

    @Test func theHintColumnYieldsToTheTitle() {
        // The hint wants 300 pt in a 400 pt row: at most 45 % (180).
        #expect(FlayerFit.hintColumnWidth(titleWidth: 100, hintWidth: 300, available: 400, spacing: 12) == 180)
        // A short hint takes what it needs.
        #expect(FlayerFit.hintColumnWidth(titleWidth: 100, hintWidth: 90, available: 400, spacing: 12) == 90)
        // Less than 45 % is left beside the title: the rest.
        #expect(FlayerFit.hintColumnWidth(titleWidth: 250, hintWidth: 300, available: 400, spacing: 12) == 138)
        // The 45 % cap never goes below 120 pt.
        #expect(FlayerFit.hintColumnWidth(titleWidth: 50, hintWidth: 300, available: 200, spacing: 12) == 120)
        // Under 120 pt left: the title is not cut, the hint is dropped.
        #expect(FlayerFit.hintColumnWidth(titleWidth: 270, hintWidth: 300, available: 400, spacing: 12) == nil)
        #expect(FlayerFit.hintColumnWidth(titleWidth: 100, hintWidth: 0, available: 400) == nil)
    }

    @Test func theTitleHintRowDropsTheHintInsteadOfCuttingTheTitle() {
        func hintShown(width: CGFloat) -> Bool {
            let row = FlayerTitleHintRow {
                Color(red: 0, green: 0, blue: 1).frame(width: 200, height: 10)
            } hint: {
                Color(red: 1, green: 0, blue: 0).frame(width: 260, height: 10)
            }
            guard let rep = bitmap(settled(row, width: width, height: 20)) else { return false }
            return (0..<Int(width)).contains { x in
                guard let color = rep.colorAt(x: Int(CGFloat(x) * CGFloat(rep.pixelsWide) / width), y: rep.pixelsHigh / 2)?.usingColorSpace(.sRGB) else { return false }
                return color.redComponent > 0.8 && color.blueComponent < 0.3
            }
        }
        func titleWidth(width: CGFloat) -> CGFloat? {
            guard let rep = bitmap(settled(FlayerTitleHintRow { Color(red: 0, green: 0, blue: 1).frame(width: 200, height: 10) } hint: { Color(red: 1, green: 0, blue: 0).frame(width: 260, height: 10) },
                                           width: width, height: 20)) else { return nil }
            var count = 0
            for x in 0..<Int(width) {
                if let color = rep.colorAt(x: Int(CGFloat(x) * CGFloat(rep.pixelsWide) / width), y: rep.pixelsHigh / 2)?.usingColorSpace(.sRGB),
                   color.blueComponent > 0.8 && color.redComponent < 0.3 { count += 1 }
            }
            return CGFloat(count)
        }
        #expect(hintShown(width: 600))
        #expect(hintShown(width: 340), "200 + 12 + 120 fits exactly")
        #expect(!hintShown(width: 320), "Less than 120 pt would be left: no hint")
        #expect((titleWidth(width: 320) ?? 0) >= 199, "The title is whole where the hint is dropped")
        #expect((titleWidth(width: 600) ?? 0) >= 199)
    }

    @Test func aPathIsCutInTheMiddleAndKeepsItsEnd() {
        let path = "/Volumes/Media Library/Films and Series/Documentaries/Alpine Trail Collection/Season 1/Extras/frames-export-folder"
        let font = FlayerFit.nsFont(.surfaceBody)
        let one = FlayerFit.textWidth(path, font: font)
        // Fits: unchanged.
        #expect(FlayerFit.middleTruncated(path, font: font, width: one + 10, maxLines: 1) == path)
        #expect(FlayerFit.middleTruncated(path, font: font, width: one / 1.9, maxLines: 2) == path)
        // Does not fit in two lines: cut in the middle, start and end kept, and the result fits.
        let width = one / 3
        let cut = FlayerFit.middleTruncated(path, font: font, width: width, maxLines: 2)
        #expect(cut.contains("\u{2026}") && cut.hasPrefix("/Volumes") && cut.hasSuffix("frames-export-folder") && cut.count < path.count)
        #expect(FlayerFit.lineCount(cut, font: font, width: width) <= 2)
        // One line.
        let single = FlayerFit.middleTruncated(path, font: font, width: one / 2, maxLines: 1)
        #expect(FlayerFit.lineCount(single, font: font, width: one / 2) == 1 && single.hasSuffix("export-folder"))
        #expect(FlayerFit.middleTruncated("", font: font, width: 100, maxLines: 2) == "")
        #expect(FlayerFit.middleTruncated(path, font: font, width: 0, maxLines: 2) == path)
    }

    @Test func aPathLabelIsAtMostTwoLinesHigh() {
        let path = "/Volumes/Media Library/Films and Series/Documentaries/Alpine Trail Collection/Season 1/Extras/frames-export-folder"
        let lineHeight = ceil(FlayerFit.nsFont(.surfaceBody).ascender - FlayerFit.nsFont(.surfaceBody).descender + FlayerFit.nsFont(.surfaceBody).leading)
        let host = settled(FlayerPathLabel(path: path), width: 230, height: 200)
        #expect(host.fittingSize.height <= lineHeight * 2 + 2, "\(host.fittingSize.height) vs \(lineHeight)")
        let wide = settled(FlayerPathLabel(path: "/tmp/a"), width: 230, height: 200)
        #expect(wide.fittingSize.height <= lineHeight + 2)
    }

    /// Pictures of the round 2 pieces for a look by eye: only when FLAYER_FITTING_PICTURES names a folder.
    @Test func picturesOfTheRoundTwoPieces() {
        guard let directory = ProcessInfo.processInfo.environment["FLAYER_FITTING_PICTURES"] else { return }
        func write(_ name: String, _ view: some View, width: CGFloat) {
            let host = settled(VStack(alignment: .leading, spacing: 14) { view }.padding(12), width: width + 24, height: 400)
            let height = host.fittingSize.height
            host.frame = NSRect(x: 0, y: 0, width: width + 24, height: height)
            host.layoutSubtreeIfNeeded()
            if let rep = bitmap(host), let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name))
            }
        }
        let segmented = FlayerFit.segmentedNaturalWidth(titles: sizeItems.map(\.title))
        let popup = FlayerFit.popupNaturalWidth(titles: sizeItems.map(\.title))
        for (name, width) in [("wide", segmented + 140), ("popup", (segmented + popup) / 2 + 100), ("stacked", popup + 30)] {
            write("choice-flayer-\(name).png", VStack(alignment: .leading, spacing: 14) {
                FlayerChoiceRow(title: "Textgröße", selection: .constant(1), items: sizeItems)
                FlayerFittingSegmented(label: "Modus", selection: .constant(1), items: sizeItems)
            }, width: width)
            write("choice-system-\(name).png", FlayerChoiceRow(title: "Textgröße", selection: .constant(1), items: sizeItems, control: .system), width: width)
        }
        let long = "Adresse des Übersetzungsdienstes im lokalen Netzwerk"
        write("group-tight.png", FlayerArrangementGroup {
            VStack(spacing: 8) {
                FlayerAdaptiveRow(minimumControlWidth: 150) { Text(long).font(.system(size: 13)) } control: { Color.gray.opacity(0.3).frame(height: 22) }
                FlayerAdaptiveRow(minimumControlWidth: 150) { Text("Token").font(.system(size: 13)) } control: { Color.gray.opacity(0.3).frame(height: 22) }
            }
        }, width: 300)
        write("path.png", VStack(alignment: .leading, spacing: 8) {
            FlayerPathLabel(path: "/Volumes/Media Library/Films and Series/Documentaries/Alpine Trail Collection/Season 1/Extras/frames-export-folder")
            FlayerPathLabel(path: "/Volumes/Media/Movies")
        }, width: 230)
    }

    // MARK: Flow (G2c)

    @Test func flowBreaksRowsAtTheAvailableWidth() {
        #expect(FlayerFlowLayout.breakLines(widths: [50, 50, 50, 50, 50], available: 120, spacing: 4) == [0..<2, 2..<4, 4..<5])
        #expect(FlayerFlowLayout.breakLines(widths: [50, 50, 50], available: 158, spacing: 4) == [0..<3])
        #expect(FlayerFlowLayout.breakLines(widths: [50, 50, 50], available: 157, spacing: 4) == [0..<2, 2..<3])
        #expect(FlayerFlowLayout.breakLines(widths: [200, 30], available: 100, spacing: 4) == [0..<1, 1..<2], "An item wider than the row sits alone")
        #expect(FlayerFlowLayout.breakLines(widths: [], available: 100, spacing: 4).isEmpty)
        #expect(FlayerFlowLayout.breakLines(widths: [10, 10, 10], available: 0, spacing: 0) == [0..<1, 1..<2, 2..<3])
    }

    @Test func flowLayoutStacksRowsWithTheLineSpacing() {
        let flow = FlayerFlowLayout(spacing: 4, lineSpacing: 6) {
            ForEach(0..<5, id: \.self) { _ in Color.clear.frame(width: 50, height: 10) }
        }
        let host = NSHostingView(rootView: flow.frame(width: 120, alignment: .topLeading))
        host.frame = NSRect(x: 0, y: 0, width: 120, height: 200)
        host.layoutSubtreeIfNeeded()
        // Three rows of 10 pt with two 6 pt gaps.
        #expect(host.fittingSize.height == 42)
        let single = NSHostingView(rootView: FlayerFlowLayout(spacing: 4) { Color.clear.frame(width: 50, height: 10); Color.clear.frame(width: 50, height: 10) }
            .frame(width: 400, alignment: .topLeading))
        single.layoutSubtreeIfNeeded()
        #expect(single.fittingSize.height == 10)
    }

    // MARK: Adaptive rows (G2c, P12)

    @Test func adaptiveRowStacksWhenTheControlWouldBeSqueezed() {
        func height(width: CGFloat) -> CGFloat {
            let row = FlayerAdaptiveRow(minimumControlWidth: 160) {
                Text("Übersetzungsschriftart (leer lassen, um den Originalstil zu behalten)").font(.system(size: 13))
            } control: {
                Color.clear.frame(height: 22)
            }
            let host = NSHostingView(rootView: row.frame(width: width, alignment: .topLeading))
            host.frame = NSRect(x: 0, y: 0, width: width, height: 300)
            host.layoutSubtreeIfNeeded()
            return host.fittingSize.height
        }
        let label = FlayerFit.textWidth("Übersetzungsschriftart (leer lassen, um den Originalstil zu behalten)", font: NSFont.systemFont(ofSize: 13))
        let sideBySide = height(width: label + 12 + 160 + 20)
        let stacked = height(width: label - 40)
        #expect(sideBySide < 30, "Label and control share one line when both fit")
        #expect(stacked > sideBySide + 18, "Otherwise the control is below the label")
    }

    @Test func adaptivePairStacksTheButtonsAtTheSameWidth() {
        func size(width: CGFloat) -> CGSize {
            let pair = FlayerAdaptivePair {
                Color.clear.frame(width: 120, height: 30)
            } second: {
                Color.clear.frame(width: 120, height: 30)
            }
            let host = NSHostingView(rootView: pair.frame(width: width, alignment: .topLeading))
            host.frame = NSRect(x: 0, y: 0, width: width, height: 200)
            host.layoutSubtreeIfNeeded()
            return host.fittingSize
        }
        #expect(size(width: 260).height == 30)
        #expect(abs(size(width: 200).height - 68) < 0.5)
    }

    // MARK: Text bugs T1-T4

    @Test func volumeOSDFollowsTheLanguage() {
        FlayerL10n.$override.withValue(.en) { #expect(FlayerRenderFixture.volumeOSDText(0.8) == "Volume 80%") }
        FlayerL10n.$override.withValue(.de) {
            let text = FlayerRenderFixture.volumeOSDText(0.8)
            #expect(text == "Lautstärke 80%" && !FlayerL10n.containsChinese(text))
        }
        FlayerL10n.$override.withValue(.zhHans) { #expect(FlayerRenderFixture.volumeOSDText(0.8) == "音量 80%") }
    }

    @Test func theErrorTextsOfTheFixturesComeFromTheRealCodePaths() {
        for language in FlayerL10n.Language.allCases where language != .zhHans {
            FlayerL10n.$override.withValue(language) {
                let texts = [FlayerRenderFixture.serverUnreachableFailure.message,
                             FlayerRenderFixture.translationConnectionFailure.message,
                             FlayerRenderFixture.dandanplayKeychainFailure,
                             FlayerRenderFixture.itemCountFootnote(4)]
                let source = FlayerL10n.$override.withValue(.zhHans) {
                    [FlayerRenderFixture.serverUnreachableFailure.message, FlayerRenderFixture.translationConnectionFailure.message,
                     FlayerRenderFixture.dandanplayKeychainFailure, FlayerRenderFixture.itemCountFootnote(4)]
                }
                for (text, original) in zip(texts, source) {
                    #expect(text != original, "\(language.rawValue) shows the Chinese text: \(text)")
                    // Japanese and Traditional Chinese use Han characters; the other languages must have none.
                    if language != .ja && language != .zhHant { #expect(!FlayerL10n.containsChinese(text), "\(language.rawValue): \(text)") }
                }
            }
        }
        FlayerL10n.$override.withValue(.en) {
            #expect(FlayerRenderFixture.serverUnreachableFailure.message == "Can't connect to the server")
            #expect(FlayerRenderFixture.serverUnreachableFailure.category == .network)
            #expect(FlayerRenderFixture.translationConnectionFailure.message.hasPrefix("Translation") || !FlayerL10n.containsChinese(FlayerRenderFixture.translationConnectionFailure.message))
            #expect(FlayerRenderFixture.dandanplayKeychainFailure.hasPrefix("Save failed: "))
            #expect(!FlayerRenderFixture.dandanplayKeychainFailure.contains("Keychain unavailable"))
        }
        FlayerL10n.$override.withValue(.de) {
            #expect(FlayerRenderFixture.serverUnreachableFailure.message == "Verbindung zum Server nicht möglich")
            #expect(FlayerRenderFixture.dandanplayKeychainFailure.hasPrefix("Sichern fehlgeschlagen: "))
        }
    }

    @Test func theDriveBrowserFooterUsesTheExistingCountString() {
        FlayerL10n.$override.withValue(.en) { #expect(FlayerRenderFixture.itemCountFootnote(4) == "4 items") }
        FlayerL10n.$override.withValue(.de) { #expect(FlayerRenderFixture.itemCountFootnote(4) == "Objekte: 4") }
        FlayerL10n.$override.withValue(.zhHant) { #expect(FlayerRenderFixture.itemCountFootnote(4) == "4 個項目") }
        FlayerL10n.$override.withValue(.zhHans) { #expect(FlayerRenderFixture.itemCountFootnote(4) == "4 项") }
    }

    @Test func traditionalChineseSearchTermIsJianSuoNotTheSimplifiedTypo() {
        let tables = [FlayerL10n.table(for: .zhHant), FlayerL10n.catalogTable(for: .zhHant)]
        for table in tables {
            for (key, value) in table { #expect(!value.contains("簡索"), "\(key) -> \(value)") }
        }
        let strings = tables[0]
        #expect(strings["简索"] == "檢索" && strings["简索…"] == "檢索…")
        #expect(FlayerL10n.catalogTable(for: .zhHant)["简索文件..."] == "檢索檔案…")
        #expect(strings["请先在简索中选择专辑"] == "請先在檢索中選擇專輯")
    }

    @Test func quickSearchPlaceholderReadsWellWithEveryCategoryName() {
        FlayerL10n.$override.withValue(.ru) {
            #expect(FL("在\("文件")中搜索").hasPrefix("Искать: "))
            #expect(!FL("在\("文件")中搜索").contains("Искать в "))
        }
        FlayerL10n.$override.withValue(.zhHant) {
            let placeholder = FL("在\("播放中")中搜索")
            #expect(placeholder.hasPrefix("搜尋：") && !placeholder.contains("中 中"))
        }
    }

    // MARK: Group across row boundaries and a row that cannot widen its container (F1)

    private let longLabel = "Adresse des Übersetzungsdienstes im lokalen Netzwerk"

    private func fieldRow(_ label: String) -> some View {
        FlayerAdaptiveRow(minimumControlWidth: 150) { Text(label).font(.system(size: 13)) } control: { Color.gray.opacity(0.3).frame(height: 22) }
    }

    @Test func theRowsOfAGroupDecideTogetherAcrossTheRowsOfAGroupedForm() {
        // A preference does not cross the rows of a grouped Form; the group is an object in the environment, so the short row stacks
        // with the long one, and the form keeps the width it is given.
        func form(grouped: Bool, width: CGFloat) -> CGSize {
            let rows = Group {
                fieldRow(longLabel)
                fieldRow("Token")
            }
            let view = Form { Section { if grouped { FlayerArrangementGroup { rows } } else { rows } } }.formStyle(.grouped)
            return settled(view, width: width, height: 600).fittingSize
        }
        let width = FlayerFit.textWidth(longLabel, font: NSFont.systemFont(ofSize: 13)) + 20
        let together = form(grouped: true, width: width), alone = form(grouped: false, width: width), wide = form(grouped: true, width: 900)
        #expect(together.height > alone.height + 12, "the short row stacks with the long one inside a grouped Form (\(together.height) against \(alone.height))")
        #expect(wide.height < together.height - 25, "both rows inline when both fit (\(wide.height) against \(together.height))")
        #expect(together.width <= width + 0.5 && wide.width <= 900.5, "the form keeps the width it is given (\(together), \(wide))")
    }

    @Test func aRowThatWasToldInlineFallsBackToStackedWhenItsContainerGetsNarrower() {
        // Wide first, so the group says "inline"; then the container shrinks below the inline form: the row stacks and never asks for
        // more than it is offered.
        let size = FlayerLocal(CGSize.zero), width = FlayerLocal<CGFloat>(700)
        struct Harness: View {
            @ObservedObject var width: FlayerLocal<CGFloat>
            @ObservedObject var size: FlayerLocal<CGSize>
            let label: String
            var body: some View {
                FlayerArrangementGroup {
                    FlayerAdaptiveRow(minimumControlWidth: 300) { Text(label).font(.system(size: 13)) } control: { Color.gray.opacity(0.3).frame(height: 22) }
                }
                .onGeometryChange(for: CGSize.self) { $0.size } action: { size.value = $0 }
                .frame(width: width.value, alignment: .topLeading)
            }
        }
        let host = NSHostingView(rootView: Harness(width: width, size: size, label: "Token"))
        host.frame = NSRect(x: 0, y: 0, width: 700, height: 300)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        func settle() {
            for _ in 0..<6 { host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.03)) }
            host.layoutSubtreeIfNeeded()
        }
        settle()
        let inlineHeight = size.value.height
        #expect(size.value.width <= 700.5 && inlineHeight < 40, "inline while it fits (\(size.value))")
        width.value = 260
        settle()
        #expect(size.value.width <= 260.5, "the row never widens its container (\(size.value))")
        #expect(size.value.height > inlineHeight + 12, "the row stacked (\(size.value.height) against \(inlineHeight))")
        width.value = 700
        settle()
        #expect(size.value.height < 40, "and goes back to inline when the room is there again (\(size.value))")
    }

    @Test func aGroupStaysOneObjectPerGroupAndAWithdrawnRowLeavesIt() {
        let group = FlayerArrangementGroupModel()
        let a = UUID(), b = UUID()
        #expect(group.arrangement == nil)
        group.report(a, fits: true)
        #expect(group.arrangement == .inline)
        group.report(b, fits: false)
        #expect(group.arrangement == .stacked)
        group.report(b, fits: nil)
        #expect(group.arrangement == .inline)
        group.report(a, fits: nil)
        #expect(group.arrangement == nil)
    }

    // MARK: Caption under a toggle (F2)

    @Test func aToggleCaptionThatWouldLeaveOneShortWordIsSetSmallerAndChineseIsNot() {
        func height(_ language: FlayerL10n.Language, width: CGFloat) -> CGFloat {
            FlayerL10n.$override.withValue(language) {
                settled(FlayerToggleRow(title: "ASS", subtitle: caption, isOn: .constant(true)), width: width).fittingSize.height
            }
        }
        // Over a range of row widths the rule takes the orphan line away in German (the caption fits one line at 0.9 where it needs
        // two at 1) and never makes a caption taller than Chinese, which keeps scale 1.
        var shorter = 0
        for width in stride(from: 400 as CGFloat, through: 480, by: 6) {
            let de = height(.de, width: width), zh = height(.zhHans, width: width)
            #expect(de <= zh, "width \(width): \(de) against \(zh)")
            if de < zh - 2 { shorter += 1 }
        }
        #expect(shorter > 0, "at some width the caption is one line at 0.9 where it is two lines at 1")
    }

    private var caption: String { "Replace the original styles of effect subtitles with the styles above, now" }

    // MARK: Ghost pill text edge (F5)

    @Test func aGhostPillInAHeaderHangsItsPaddingOutsideTheEdgeSoTheTextEndsAtTheColumn() {
        func width(style: FlayerPillButton.Style, aligned: Bool) -> CGFloat {
            NSHostingView(rootView: FlayerPillButton(title: "Reset All", style: style, size: .compact) {}
                .environment(\.flayerGhostPillAlignsText, aligned).fixedSize()).fittingSize.width
        }
        // The layout width shrinks by the pill's own padding, so its text edge lands on the trailing edge of the column.
        #expect(abs((width(style: .ghost, aligned: false) - width(style: .ghost, aligned: true)) - FlayerMetrics.chipPadding) < 0.5)
        #expect(width(style: .secondary, aligned: false) == width(style: .secondary, aligned: true), "a pill with a plate keeps its plate on the edge")
    }

    // MARK: Titles without a lone last word (E4)

    private let frenchTitle = "Choisir un volume réseau, un partage SMB ou un serveur multimédia"

    private func loneWordWidth(_ text: String, font: NSFont) -> CGFloat {
        // The width of the first line "…un serveur", so that the last word falls alone on the second line.
        let head = text.components(separatedBy: " ").dropLast().joined(separator: " ")
        return ceil(FlayerFit.textWidth(head, font: font)) + 2
    }

    @Test func aTitleThatWouldEndWithOneWordAloneGetsABalancedColumn() {
        let font = FlayerFit.nsFont(.sectionTitle)
        let available = loneWordWidth(frenchTitle, font: font)
        let natural = FlayerFit.titleBreak(frenchTitle, font: font, width: available)
        #expect(natural.lines == 2 && natural.lastLineWords == 1 && FlayerFit.isLoneLastWord(frenchTitle, natural))
        guard let column = FlayerFit.balancedTitleWidth(frenchTitle, font: font, available: available) else {
            Issue.record("a balanced column exists"); return
        }
        let balanced = FlayerFit.titleBreak(frenchTitle, font: font, width: column)
        #expect(column < available && balanced.lines == 2 && balanced.lastLineWords >= 2, "\(balanced) at \(column)")
    }

    @Test func aTitleThatFitsOnOneLineOrAlreadyEndsWithSeveralWordsIsLeftAlone() {
        let font = FlayerFit.nsFont(.sectionTitle)
        let whole = FlayerFit.textWidth(frenchTitle, font: font)
        #expect(FlayerFit.balancedTitleWidth(frenchTitle, font: font, available: whole + 20) == nil)
        #expect(FlayerFit.balancedTitleWidth(frenchTitle, font: font, available: whole * 0.62) == nil || FlayerFit.titleBreak(frenchTitle, font: font, width: whole * 0.62).lastLineWords <= 1)
        #expect(FlayerFit.balancedTitleWidth(frenchTitle, font: font, available: 0) == nil)
        #expect(FlayerFit.balancedTitleWidth(frenchTitle, font: font, available: .infinity) == nil)
    }

    @Test func twoWordsThatEachNeedALineCannotBeBalancedAndStayAsTheyAre() {
        let font = FlayerFit.nsFont(.cardTitle)
        let text = "Übersetzungsdienstadresse Netzwerkfreigabe"
        let available = FlayerFit.textWidth(text, font: font) * 0.7
        #expect(FlayerFit.balancedTitleWidth(text, font: font, available: available) == nil)
    }

    @Test func aTitleWithoutSpacesIsJudgedByItsLastLinesCharacters() {
        let font = FlayerFit.nsFont(.cardTitle)
        let text = "ネットワークボリュームやSMB共有またはメディアサーバを選択"
        // Whatever width is chosen, a balanced column never adds a line.
        for available in stride(from: 90.0, through: 260.0, by: 7.0) {
            let natural = FlayerFit.titleBreak(text, font: font, width: available)
            if let column = FlayerFit.balancedTitleWidth(text, font: font, available: available) {
                let balanced = FlayerFit.titleBreak(text, font: font, width: column)
                #expect(balanced.lines == natural.lines && balanced.lastLineCharacters > FlayerLineBreaks.orphanLimit)
            }
        }
    }

    @Test func theBalancedTitleViewDrawsTheBalancedColumnAndSimplifiedChineseKeepsItsBreaks() {
        let font = FlayerFit.nsFont(.sectionTitle)
        let available = loneWordWidth(frenchTitle, font: font)
        func size(_ language: FlayerL10n.Language, _ title: String) -> CGSize {
            let box = FlayerLocal(CGSize.zero)
            struct Probe: View {
                let title: String
                @ObservedObject var box: FlayerLocal<CGSize>
                var body: some View {
                    FlayerBalancedTitle(text: title, style: .sectionTitle)
                        .onGeometryChange(for: CGSize.self) { $0.size } action: { box.value = $0 }
                }
            }
            FlayerL10n.$override.withValue(language) {
                _ = settled(Probe(title: title, box: box), width: available)
            }
            return box.value
        }
        let balanced = size(.fr, frenchTitle)
        let natural = FlayerFit.titleBreak(frenchTitle, font: font, width: available)
        #expect(balanced.width < available - 2, "the title is set in the narrower balanced column (\(balanced), \(available))")
        #expect(abs(balanced.height - size(.fr, "Choisir un volume réseau, un partage SMB ou un\nserveur multimédia").height) < 4, "two lines, as before (\(natural.lines))")
        let chinese = size(.zhHans, "选择网络卷、SMB 共享或媒体服务器，然后继续浏览")
        #expect(chinese.width > 0)
    }
}
