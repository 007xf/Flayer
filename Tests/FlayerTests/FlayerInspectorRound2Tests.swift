import AppKit
import SwiftUI
import Testing
@testable import Flayer

/// Layout round 2, lane "player-inspector": one look for the inspector's menus (D4), the subtitle chips (D12), the caption under a
/// toggle (D15), the HUD's seconds (D17) and the gaps of label / value columns (D18).
@Suite("Flayer inspector layout round 2", .serialized)
@MainActor struct FlayerInspectorRound2Tests {
    /// Hosts a view in a window of `width` points on a white background, lets layout settle and returns the host.
    private func settled<V: View>(_ view: V, width: CGFloat, height: CGFloat = 400) -> NSHostingView<AnyView> {
        _ = NSApplication.shared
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

    private func inked(_ rep: NSBitmapImageRep, x: Int, y: Int) -> Bool {
        let scale = CGFloat(rep.pixelsWide) / CGFloat(rep.size.width)
        guard let color = rep.colorAt(x: Int(CGFloat(x) * scale), y: Int(CGFloat(y) * scale))?.usingColorSpace(.sRGB) else { return false }
        return color.redComponent < 0.99 || color.greenComponent < 0.99 || color.blueComponent < 0.99
    }

    private var track: CGFloat { FlayerFit.segmentedTrackHeight }

    // MARK: D4 menus

    @Test func anInspectorMenuDrawsItsPlateAtTheHeightOfASegmentedTrack() {
        let natural = settled(InspectorMenu(title: "Original") { Button("Original") {} }, width: 320)
        #expect(abs(natural.fittingSize.height - track) < 1, "\(natural.fittingSize)")
        let fills = settled(InspectorMenu(title: "Original", fills: true) { Button("Original") {} }, width: 320)
        #expect(abs(fills.fittingSize.height - track) < 1)
        if let rep = bitmap(fills) {
            #expect(inked(rep, x: 10, y: Int(track / 2)) && inked(rep, x: 310, y: Int(track / 2)), "The plate runs from edge to edge")
        } else {
            Issue.record("no bitmap")
        }
        if let rep = bitmap(natural) {
            #expect(inked(rep, x: 10, y: Int(track / 2)), "The plate is really drawn")
            #expect(!inked(rep, x: 310, y: Int(track / 2)), "and the content-sized form does not reach the far edge")
        }
    }

    @Test func aMenuRowKeepsTheMenuOnTheLabelsRowOnlyWhileBothFit() {
        let label = "Effects of the picture"
        let title = "Smart"
        func height(_ width: CGFloat) -> CGFloat {
            settled(InspectorMenuRow(label: label, title: title) { Button(title) {} }, width: width).fittingSize.height
        }
        let wide = height(320)
        #expect(wide < track + FlayerSpace.xs * 2 + 6, "One line: label and menu side by side (\(wide))")
        let narrow = height(150)
        #expect(narrow > wide + 10, "Label above and menu below when they do not fit (\(narrow) against \(wide))")
        let host = settled(InspectorMenuRow(label: label, title: title) { Button(title) {} }, width: 150)
        if let rep = bitmap(host) {
            #expect(inked(rep, x: 146, y: Int(host.fittingSize.height) - Int(track / 2) - Int(FlayerSpace.xs)),
                    "The stacked menu keeps its plate at the full width of the row")
        }
    }

    @Test func neighbouringMenuRowsDecideTogether() {
        let width = InspectorFit.contentWidth(textScale: 1)
        func pair(_ firstLabel: String, _ firstTitle: String, _ secondLabel: String, _ secondTitle: String) -> some View {
            FlayerArrangementGroup {
                VStack(alignment: .leading, spacing: 0) {
                    InspectorMenuRow(label: firstLabel, title: firstTitle, symbol: "wand.and.stars") { Button(firstTitle) {} }
                    InspectorMenuRow(label: secondLabel, title: secondTitle, symbol: "list.number") { Button(secondTitle) {} }
                }
            }
        }
        func alone(_ label: String, _ title: String) -> CGFloat {
            settled(InspectorMenuRow(label: label, title: title, symbol: "list.number") { Button(title) {} }, width: width).fittingSize.height
        }
        func together(_ pairView: some View) -> CGFloat { settled(pairView, width: width, height: 600).fittingSize.height }
        // Simplified Chinese keeps both menus on their labels' rows.
        FlayerL10n.$override.withValue(.zhHans) {
            let height = together(pair(FL("预设"), FL("选择预设"), FL("着色器链"), FL("编辑着色器链")))
            #expect(abs(height - 2 * alone(FL("预设"), FL("选择预设"))) < 1.5, "zh: \(height)")
        }
        // Where the long chain menu does not fit beside its label, the short row beside it stacks too.
        for language in [FlayerL10n.Language.ru, .de, .ja, .es] {
            FlayerL10n.$override.withValue(language) {
                let first = (FL("预设"), FL("选择预设")), second = (FL("着色器链"), FL("编辑着色器链"))
                let height = together(pair(first.0, first.1, second.0, second.1))
                #expect(height > alone(first.0, first.1) + alone(second.0, second.1) + 12, "\(language): the pair is stacked (\(height))")
            }
        }
        // A run is stacked as soon as one row is too wide, however short the other is.
        let long = String(repeating: "Wide menu title ", count: 4)
        let inline = alone("Presets", "Pick")
        let mixed = together(pair("Presets", "Pick", "Chain", long))
        #expect(mixed > inline + alone("Chain", long) + 12, "the short row is stacked with the long one (\(mixed))")
        let calm = together(pair("Presets", "Pick", "Chain", "Edit"))
        #expect(abs(calm - 2 * inline) < 1.5, "two short rows stay on their labels' rows (\(calm))")
        // A row of a group never makes its container wider than it offers.
        #expect(settled(pair("Presets", "Pick", "Chain", long), width: width, height: 600).fittingSize.width <= width + 0.5)
    }

    // MARK: D12 chips

    private func chips(_ titles: [String], symbol: String? = "plus") -> [InspectorChip] {
        titles.map { InspectorChip(title: $0, symbol: symbol) {} }
    }

    @Test func theChipGroupsKeepTheirTwoRowsWhenTheyFitAndFlowTogetherWhenTheyDoNot() {
        func groups(_ width: CGFloat, _ titles: [String]) -> NSHostingView<AnyView> {
            settled(InspectorChipGroups(first: chips(Array(titles.prefix(2))), second: chips(Array(titles.dropFirst(2)))), width: width)
        }
        let pill = settled(FlayerPillButton(title: "Load", symbol: "plus", size: .compact) {}, width: 200).fittingSize.height
        let rows = groups(400, ["Load", "Translate", "Online", "Recognise", "Browse"])
        // Two rows of chips plus the 6 pt paddings and the 2 pt between the groups.
        #expect(abs(rows.fittingSize.height - (pill * 2 + FlayerSpace.gap * 3 + FlayerSpace.xxs)) < 1, "\(rows.fittingSize)")
        // A width the two rows do not fit in, where the natural-width chips still pair up: flow, one padding on top and bottom.
        let flowed = groups(250, ["Load", "Translate", "Online", "Recognise", "Browse"])
        #expect(flowed.fittingSize.width <= 250.5)
        #expect(flowed.fittingSize.height < pill * 4, "\(flowed.fittingSize)")
    }

    @Test func aHyphenIsABreakPointOnlyBetweenTwoLetters() {
        let font = FlayerFit.nsFont(.cardCaption, emphasized: true)
        func widest(_ text: String) -> CGFloat { FlayerFit.widestUnbreakable(in: text, font: font, breakingAfterHyphens: true) }
        func whole(_ text: String) -> CGFloat { FlayerFit.textWidth(text, font: font) }
        // Between two letters, with U+002D and with U+2010: the piece before the break keeps its hyphen.
        #expect(widest("ИИ-распознавание") == max(whole("ИИ-"), whole("распознавание")))
        #expect(widest("ab\u{2010}cd") == max(whole("ab\u{2010}"), whole("cd")))
        // Never at the start or the end, before or after a digit, or next to another hyphen or a space.
        for text in ["-abc", "abc-", "abc-1", "1-abc", "a--b", "a - b", "Wi-Fi 6-core", "abc\u{2010}", "\u{2010}abc"] {
            let pieces = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            let expected = pieces.map { whole($0) }.max() ?? 0
            let characters = Array(text)
            let breaks = characters.indices.filter { FlayerFit.isBreakingHyphen(characters, at: $0) }
            if text == "Wi-Fi 6-core" { #expect(breaks.count == 1, "only the hyphen in Wi-Fi is between two letters") } else {
                #expect(breaks.isEmpty, "\"\(text)\" has no break point"); #expect(widest(text) == expected, "\"\(text)\"")
            }
        }
        // The default keeps a hyphenated word as one unit (the live-browser tiles rely on it).
        #expect(FlayerFit.widestUnbreakable(in: "OPENREC / mellow\u{2011}fan", font: font) == whole("mellow\u{2011}fan"))
        #expect(FlayerFit.widestUnbreakable(in: "mellow-fan", font: font) == whole("mellow-fan"))
        #expect(widest("mellow-fan") == max(whole("mellow-"), whole("fan")))
    }

    @Test func aChipTitleWithoutAHyphenThatDoesNotFitStillGivesOneColumn() {
        let width = InspectorFit.contentWidth(textScale: 1)
        let titles = ["Load a subtitle file now", "Translate the subtitles", "Search online subtitles", "Recognise speech with AI", "Browse"]
        // A hyphen before a digit, or at an end, does not help.
        for word in [String(repeating: "W", count: 6) + "-1" + String(repeating: "W", count: 6), String(repeating: "W", count: 30) + "-",
                     "-" + String(repeating: "W", count: 30)] {
            #expect(InspectorFit.chipArrangement((titles.dropLast() + [word]).map { ($0, true) }, width: width, scale: 1) == .grid(columns: 1), "\(word)")
        }
        // Between letters, the same length breaks and fits.
        let split = String(repeating: "W", count: 6) + "-" + String(repeating: "W", count: 6)
        #expect(InspectorFit.chipArrangement((titles.dropLast() + [split]).map { ($0, true) }, width: width, scale: 1) == .grid(columns: 2))
    }

    @Test func noChipTitleIsCutOrBrokenElsewhereInAnyLanguage() {
        let width = InspectorFit.contentWidth(textScale: 1)
        let font = FlayerFit.nsFont(.cardCaption, emphasized: true)
        for language in FlayerInspectorLayoutTests.languages {
            FlayerL10n.$override.withValue(language) {
                let titles = [FL("加载字幕"), FL("翻译字幕"), FL("在线字幕"), FL("AI 识别"), FL("浏览")]
                let chips = titles.map { (title: $0, hasSymbol: true) }
                let arrangement = InspectorFit.chipArrangement(chips, width: width, scale: 1)
                if language == .zhHans { #expect(arrangement == .flow, "Simplified Chinese keeps its pills") }
                guard arrangement == .grid(columns: 2) else { return }
                let room = InspectorFit.chipTitleWidth(chipWidth: (width - FlayerSpace.sm) / 2, hasSymbol: true, scale: 1)
                for title in titles {
                    // Every unit (a word, or a hyphen-separated part of one) fits the room, and the title takes at most two lines.
                    #expect(FlayerFit.widestUnbreakable(in: title, font: font, breakingAfterHyphens: true) <= room, "\(language): \"\(title)\"")
                    #expect(FlayerFit.lineCount(title, font: font, width: room) <= 2, "\(language): \"\(title)\"")
                    // A title with no hyphen between letters is never allowed to break inside a word.
                    let characters = Array(title)
                    if !characters.indices.contains(where: { FlayerFit.isBreakingHyphen(characters, at: $0) }) {
                        #expect(FlayerFit.widestUnbreakable(in: title, font: font, breakingAfterHyphens: true) == FlayerFit.widestUnbreakable(in: title, font: font))
                    }
                }
            }
        }
    }

    @Test func chipsThatCannotPairAtTheirNaturalWidthShareRowsTwoToARowWhenTitlesMayWrap() {
        let width = InspectorFit.contentWidth(textScale: 1)
        // Pairs at natural width: no grid.
        #expect(InspectorFit.chipArrangement([("Load", true), ("Translate", true), ("Online", true), ("Recognise", true), ("Browse", true)], width: width, scale: 1) == .flow)
        // Titles of several words that are too wide to pair on one line but wrap into two inside a half-width chip: two columns.
        let wrapping = ["Load a subtitle file now", "Translate the subtitles", "Search online subtitles", "Recognise speech with AI", "Browse"]
        #expect(InspectorFit.chipArrangement(wrapping.map { ($0, true) }, width: width, scale: 1) == .grid(columns: 2))
        // A title may break after a hyphen that is already in it ("ИИ-распознавание" -> "ИИ-" / "распознавание"), so every Russian
        // title fits in two lines at half a chip and the chips go two to a row.
        let russian = FlayerL10n.$override.withValue(.ru) {
            [FL("加载字幕"), FL("翻译字幕"), FL("在线字幕"), FL("AI 识别"), FL("浏览")].map { (title: $0, hasSymbol: true) }
        }
        #expect(InspectorFit.chipArrangement(russian, width: width, scale: 1) == .grid(columns: 2))
        // With a non-breaking hyphen (U+2011) there is nothing to break at, and the same width is not enough: one column.
        #expect(InspectorFit.chipArrangement(russian.map { (title: $0.title.replacingOccurrences(of: "-", with: "\u{2011}"), hasSymbol: true) },
                                             width: width, scale: 1) == .grid(columns: 1))
        // A word wider than half a chip cannot wrap into one: a column of full-width chips.
        let unbreakable = String(repeating: "W", count: 30)
        #expect(InspectorFit.chipArrangement(wrapping.map { ($0 + " " + unbreakable, true) }, width: width, scale: 1) == .grid(columns: 1))
        // The grid is made of equal-width chips, two to a row: three rows hold five chips.
        func host(_ titles: [String]) -> NSHostingView<AnyView> {
            settled(InspectorChipGroups(first: chips(Array(titles.prefix(2))), second: chips(Array(titles.dropFirst(2)))), width: width)
        }
        let paired = host(wrapping).fittingSize
        let single = host(wrapping.map { $0 + " " + unbreakable }).fittingSize
        #expect(paired.width <= width + 0.5 && single.width <= width + 0.5)
        #expect(paired.height < single.height - 40, "two columns are shorter than one: \(paired.height) against \(single.height)")
    }

    // MARK: D15 caption under a toggle

    @Test func theCaptionUnderAToggleIsNeverTallerThanTheDesignSystemsAndChineseIsTheSame() {
        let width = InspectorFit.contentWidth(textScale: 1)
        func height<V: View>(_ language: FlayerL10n.Language, _ view: V) -> CGFloat {
            FlayerL10n.$override.withValue(language) { settled(view, width: width, height: 200).fittingSize.height }
        }
        for language in FlayerInspectorLayoutTests.languages {
            let (title, caption) = FlayerL10n.$override.withValue(language) { (FL("覆盖 ASS 样式"), FL("用上面的样式替换特效字幕的原有样式")) }
            let ours = height(language, FlayerToggleRow(title: title, subtitle: caption, isOn: .constant(false)))
            // The row as it was drawn before the orphan rule: the caption at full size.
            let plain = height(language, HStack(alignment: .center, spacing: FlayerSpace.md) {
                VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                    Text(title).flayerFont(.body)
                    Text(caption).flayerFont(.caption).fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Toggle(title, isOn: .constant(false)).labelsHidden().toggleStyle(.switch).controlSize(.small)
            }.padding(.vertical, FlayerSpace.xs))
            #expect(ours <= plain + 0.5, "\(language): \(ours) against \(plain)")
            if language == .zhHans { #expect(abs(ours - plain) < 0.5, "Simplified Chinese keeps the plain row") }
        }
    }

    // MARK: D17 seconds in the HUD

    @Test func theHudsCacheDurationUsesTheLocalisedSecondsUnit() {
        FlayerL10n.$override.withValue(.ru) {
            #expect(FlayerL10n.decimal(FL("%.1f 秒"), 330).hasSuffix(" с"))
        }
        FlayerL10n.$override.withValue(.ja) {
            #expect(FlayerL10n.decimal(FL("%.1f 秒"), 330).hasSuffix("秒"))
        }
    }

    // MARK: F4 playback-info pieces

    @Test func aValueWrapsOnlyAtItsSeparatorsAndKeepsEveryCharacter() {
        let values: [String?] = ["h264", nil, "Dropped 0 / Decoder dropped 0", "", "00:12 / 01:00:00"]
        let pieces = PlaybackInfoHUD.pieces(of: values)
        #expect(pieces == ["h264 ·", "Dropped 0 /", "Decoder dropped 0 ·", "00:12 /", "01:00:00"])
        // Joined by one space the pieces give the running text again: nothing is lost, nothing is broken inside a word.
        #expect(pieces.joined(separator: " ") == values.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
        #expect(PlaybackInfoHUD.pieces(of: [nil, ""]).isEmpty)
        #expect(PlaybackInfoHUD.pieces(of: ["ドロップフレーム 0"]) == ["ドロップフレーム 0"])
    }

    @Test func theCardGrowsForItsWidestPieceUpToTheMaximumAndKeepsTheChineseWidthOtherwise() {
        #expect(PlaybackInfoHUD.cardWidth(labelColumn: FlayerSpace.xxl, widestPiece: 120) == FlayerMetrics.hudWidth)
        #expect(PlaybackInfoHUD.cardWidth(labelColumn: FlayerSpace.xxl, widestPiece: 330) > FlayerMetrics.hudWidth)
        #expect(PlaybackInfoHUD.cardWidth(labelColumn: FlayerSpace.xxl, widestPiece: 2_000) == PlaybackInfoHUD.maximumWidth)
        // The widest card lies inside the video area at the smallest window.
        #expect(PlaybackInfoHUD.maximumWidth + FlayerSpace.chromeInset * 2 <= FlayerMetrics.minimumWindow.width)
    }

    // MARK: E5 durations

    @Test func aFormattedDurationNeverBreaksInsideItselfExceptInSimplifiedChinese() {
        for language in FlayerInspectorLayoutTests.languages where language != .zhHans {
            FlayerL10n.$override.withValue(language) {
                for seconds: Double in [30, 45 * 60, 3 * 3600 + 9 * 60 + 20] {
                    let text = FlayerFormat.liveElapsed(seconds)
                    #expect(!text.contains(" "), "\(language): \"\(text)\" holds an ordinary space")
                    if [.es, .fr, .de, .ru, .en, .ptBR].contains(language) { #expect(text.contains("\u{00A0}"), "\(language): \"\(text)\"") }
                }
            }
        }
        FlayerL10n.$override.withValue(.es) {
            #expect(FlayerFormat.liveElapsed(3 * 3600 + 9 * 60) == "3\u{00A0}h\u{00A0}9\u{00A0}min")
        }
        FlayerL10n.$override.withValue(.zhHans) {
            #expect(FlayerFormat.liveElapsed(2 * 3600 + 13 * 60) == "2 小时 13 分")
        }
    }

    // MARK: D18 shader summary labels

    @Test func theShaderSummaryLetsItsWidestLabelStayOnOneLineWhenSixtyPercentIsEnough() {
        let width = InspectorFit.contentWidth(textScale: 1)
        let font = FlayerFit.nsFont(.cardCaption)
        for language in FlayerInspectorLayoutTests.languages {
            FlayerL10n.$override.withValue(language) {
                let labels = [FL("缩放前"), FL("缩放后")]
                let share = InspectorFit.shaderLabelShare(labels: labels, scale: 1)
                let widest = labels.map { FlayerFit.textWidth($0, font: font) }.max() ?? 0
                #expect(share == InspectorFit.labelShare || share == InspectorFit.shaderLabelWiderShare)
                // Whenever the wider share is taken, it is what lets the widest label fit on one line.
                if share > InspectorFit.labelShare { #expect(widest > width * InspectorFit.labelShare && widest <= width * share, "\(language)") }
                if language == .zhHans { #expect(share == InspectorFit.labelShare) }
            }
        }
        FlayerL10n.$override.withValue(.ptBR) {
            #expect(InspectorFit.shaderLabelShare(labels: [FL("缩放前"), FL("缩放后")], scale: 1) == InspectorFit.shaderLabelWiderShare)
        }
    }
}
