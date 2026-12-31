import AppKit
import SwiftUI
import Testing
@testable import Flayer

@Suite("Shared UI 073: controls, rows and metrics", .serialized)
@MainActor struct SharedUI073ControlsTests {
    private func fitting<V: View>(_ view: V, width: CGFloat? = nil) -> CGSize {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: view.frame(width: width).environment(\.flayerTextScale, 1))
        return host.fittingSize
    }

    private final class KeyableAXWindow: NSWindow { override var canBecomeKey: Bool { true } }

    /// An offscreen host, never ordered on screen. A keyable borderless fixture has no window-chrome close button
    /// that could be mistaken for the sheet's own action.
    private func hosted<V: View, R>(_ view: V, width: CGFloat, height: CGFloat, scheme: ColorScheme = .light,
                                    inspectAccessibility: Bool = false,
                                    inspect: (NSView) throws -> R) rethrows -> R {
        _ = NSApplication.shared
        let view = view.frame(width: width, height: height)
            .background(scheme == .light ? Color.white : Color.black)
            .coordinateSpace(name: "flayerLayoutProbe")
            .environment(\.flayerTextScale, 1)
            .environment(\.flayerHoverOverride, false)
            .environment(\.colorScheme, scheme)
        let host = NSHostingView(rootView: view)
        host.frame = CGRect(x: 0, y: 0, width: width, height: height)
        let window: NSWindow = inspectAccessibility
            ? KeyableAXWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            : NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
        window.contentView = host
        if inspectAccessibility {
            // As in the offscreen renderer: key within this test process, never order the window in.
            window.makeKey()
            _ = window.makeFirstResponder(host)
        }
        host.layoutSubtreeIfNeeded()
        _ = RunLoop.main.run(mode: .default, before: .distantPast)
        host.layoutSubtreeIfNeeded()
        return try withExtendedLifetime(window) { try inspect(host) }
    }

    private func bitmap(_ host: NSView) throws -> NSBitmapImageRep {
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        return rep
    }

    private func rgb(_ rep: NSBitmapImageRep, x: CGFloat, y: CGFloat) -> (r: CGFloat, g: CGFloat, b: CGFloat) {
        let px = Int(x * CGFloat(rep.pixelsWide) / rep.size.width)
        let py = Int(y * CGFloat(rep.pixelsHigh) / rep.size.height)
        guard let c = rep.colorAt(x: px, y: py)?.usingColorSpace(.sRGB) else { return (.nan, .nan, .nan) }
        return (c.redComponent, c.greenComponent, c.blueComponent)
    }

    private func samples(_ rep: NSBitmapImageRep, in area: CGRect) -> [CGFloat] {
        (Int(ceil(area.minY))..<Int(floor(area.maxY))).flatMap { y in
            (Int(ceil(area.minX))..<Int(floor(area.maxX))).map { x in
                let c = rgb(rep, x: CGFloat(x), y: CGFloat(y))
                return (c.r + c.g + c.b) / 3
            }
        }
    }

    @Test func signedAndOneWaySliderExtentsClampWithoutPhantomFill() {
        func geometry(_ value: Double, _ range: ClosedRange<Double> = -2...2,
                      mark: Double? = nil, width: CGFloat = 100) -> FlayerSlider.TrackGeometry {
            FlayerSlider.trackGeometry(value: value, range: range, centerMark: mark, width: width, trackHeight: 4)
        }
        #expect(geometry(-2).fill == 0...50)
        #expect(geometry(-1).fill == 25...50)
        #expect(geometry(0).fill == 50...50)
        #expect(geometry(1).fill == 50...75)
        #expect(geometry(2).fill == 50...100)
        #expect(geometry(-9) == geometry(-2) && geometry(9) == geometry(2))
        #expect(geometry(-1, mark: 1).fill == 25...75)
        #expect(geometry(1, mark: 1).fill == 75...75)
        #expect(geometry(2, mark: 1).markX == 75)
        #expect(geometry(0, -3...1).fill == 75...75, "zero, not the geometric midpoint")
        #expect(geometry(0, 0...2, mark: 1).fill == 0...0)
        #expect(geometry(0.01, 0...2, mark: 1).fill == 0...4)
        #expect(geometry(1, 0...2, mark: 1).fill == 0...50)
        #expect(geometry(3, 0...2, mark: 1).fill == 0...100)
        #expect(geometry(-2, -2...0).fill == 0...0 && geometry(0, -2...0).fill == 0...100)
        #expect(geometry(0, 0...0, mark: 0).fill == 0...0)
        #expect(geometry(1, 0...2, width: 2).fill == 0...2)
    }

    /// A one-way control whose mark is the value that changes nothing (a zoom of 50 to 300 %, 100 % is the picture as it is).
    @Test func aSliderThatStartsAtItsMarkHasNoFillOnItAndFillsToBothSides() {
        func zoom(_ value: Double, fromMark: Bool = true) -> FlayerSlider.TrackGeometry {
            FlayerSlider.trackGeometry(value: value, range: 50...300, centerMark: 100, fillsFromMark: fromMark, width: 100, trackHeight: 4)
        }
        #expect(zoom(100).fill == 20...20 && zoom(100).valueX == 20 && zoom(100).markX == 20)
        #expect(zoom(50).fill == 0...20 && zoom(300).fill == 20...100)
        #expect(zoom(200).fill == 20...60 && zoom(75).fill == 10...20)
        #expect(zoom(100, fromMark: false).fill == 0...20, "without it the mark stays a tick")
        #expect(FlayerSlider.trackGeometry(value: 150, range: 50...300, centerMark: nil, fillsFromMark: true, width: 100, trackHeight: 4).fill == 0...40,
                "no mark, nothing to start from")
    }

    @Test func sliderDrawsItsSignedExtentAndKeepsTheTickOverAFullOneWayFill() throws {
        let signed = FlayerSlider(value: .constant(0.5), range: -1...1, tint: AnyShapeStyle(Color.red), showsKnob: false)
        let paint = try hosted(signed, width: 100, height: 18, inspect: bitmap)
        let empty = rgb(paint, x: 24, y: 9)
        let filled = rgb(paint, x: 63, y: 9)
        #expect(abs(empty.r - empty.g) < 0.05 && filled.r - filled.g > 0.5)
        let minimum = FlayerSlider(value: .constant(0), range: 0...2, tint: AnyShapeStyle(Color.red), showsKnob: false)
        let low = try hosted(minimum, width: 100, height: 18, inspect: bitmap)
        let start = rgb(low, x: 2, y: 9)
        #expect(abs(start.r - start.g) < 0.05, "no residual dot at the lower bound")
        // The fill covers only the middle four points. The exposed ends remain tertiary on a visible ground.
        for scheme in [ColorScheme.light, .dark] {
            let actual = try sliderPaint(value: 2, mark: 1, scheme: scheme)
            let reference = try sliderPaint(value: 2, mark: nil, reference: FlayerPalette.OnVideo.textTertiary(increasedContrast: false),
                                            covered: true, scheme: scheme)
            let empty = try sliderPaint(value: 2, mark: nil, scheme: scheme)
            #expect(deviceRow(actual, at: 5) == deviceRow(reference, at: 5) && deviceRow(actual, at: 5) != deviceRow(empty, at: 5))
            #expect(deviceRow(actual, at: 9) == deviceRow(reference, at: 9) && deviceRow(actual, at: 9) != deviceRow(empty, at: 9))
            let mid = CGRect(x: 46, y: 2, width: 9, height: 14)
            #expect(samples(actual, in: mid) == samples(reference, in: mid), "\(scheme): one 1 × 10 pt tertiary tick with a black segment inside the 4-pt track")
            #expect(rgb(actual, x: 50, y: 9).r < 0.1 && rgb(actual, x: 49, y: 9).r > 0.9 && rgb(actual, x: 51, y: 9).r > 0.9)
        }
    }

    /// An odd width puts the one-point centred line on whole point boundaries (the image can be 1× or 2×).
    private func sliderPaint(value: Double, mark: Double?, range: ClosedRange<Double> = 0...2,
                             reference: Color? = nil, covered: Bool = false,
                             scheme: ColorScheme, increased: Bool = false) throws -> NSBitmapImageRep {
        let view = FlayerSlider(value: .constant(value), range: range, tint: AnyShapeStyle(Color.white), showsKnob: false, centerMark: mark)
            .overlay {
                if let reference {
                    Rectangle().fill(reference).frame(width: 1, height: 10)
                        .overlay { if covered { Rectangle().fill(FlayerPalette.OnVideo.canvas).frame(width: 1, height: 4) } }
                }
            }
            .background(Color(white: 0.5))
            .environment(\.flayerFamily, .onVideo)
            .environment(\.flayerAccessibility, FlayerAccessibilityOverride(increaseContrast: increased))
        return try hosted(view, width: 101, height: 18, scheme: scheme, inspect: bitmap)
    }

    /// Indexed in actual bitmap pixels, not integral points (the final Retina column is not a whole point).
    private func devicePixel(_ rep: NSBitmapImageRep, _ x: Int, _ y: Int) -> CGFloat {
        rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)?.redComponent ?? -1
    }

    private func deviceRow(_ rep: NSBitmapImageRep, at y: CGFloat) -> [CGFloat] {
        let py = min(rep.pixelsHigh - 1, Int(y * CGFloat(rep.pixelsHigh) / rep.size.height))
        return (0..<rep.pixelsWide).map { devicePixel(rep, $0, py) }
    }

    @Test func bipolarStartAndTheRoundedEndOfAOneWayFillDoNotBlackenTheTick() throws {
        for value in [0.0, 0.5, -0.5] {
            let actual = try sliderPaint(value: value, mark: 0, range: -1...1, scheme: .dark)
            let ref = try sliderPaint(value: value, mark: nil, range: -1...1, reference: FlayerPalette.OnVideo.textTertiary(increasedContrast: false), scheme: .dark)
            for y: CGFloat in [5, 9] { #expect(deviceRow(actual, at: y) == deviceRow(ref, at: y), "mark at the signed fill origin; value \(value)") }
        }
        // Width 101: 0.02 = 1.01 pt past the mark (still in the fill cap); 0.05 = 2.525 pt (inside).
        for (value, covered) in [(1.0, false), (1.02, false), (1.05, true)] {
            let actual = try sliderPaint(value: value, mark: 1, scheme: .dark)
            let ref = try sliderPaint(value: value, mark: nil, reference: FlayerPalette.OnVideo.textTertiary(increasedContrast: false),
                                      covered: covered, scheme: .dark)
            for y: CGFloat in [5, 9] { #expect(deviceRow(actual, at: y) == deviceRow(ref, at: y), "inside rounded end; value \(value)") }
        }
    }

    @Test func emptySliderTickIsExactlyOneVideoTertiaryLineAtBothContrastSettings() throws {
        let area = CGRect(x: 46, y: 2, width: 9, height: 14)
        for scheme in [ColorScheme.light, .dark] {
            for increased in [false, true] {
                let actual = try sliderPaint(value: 0, mark: 1, scheme: scheme, increased: increased)
                let base = try sliderPaint(value: 0, mark: nil, scheme: scheme, increased: increased)
                let reference = try sliderPaint(value: 0, mark: nil, reference: FlayerPalette.OnVideo.textTertiary(increasedContrast: increased),
                                                scheme: scheme, increased: increased)
                #expect(samples(actual, in: area) == samples(reference, in: area))
                #expect(samples(actual, in: area) != samples(base, in: area), "the empty track still has its tick")
                for y: CGFloat in [5, 9] {
                    #expect(deviceRow(actual, at: y) == deviceRow(reference, at: y) && deviceRow(actual, at: y) != deviceRow(base, at: y))
                }
            }
        }
    }

    @Test func oneWayRangeEndTicksLeaveNoLeftOrRightArtifact() throws {
        for value in [0.0, 1.3, 2.0] {
            let base = try sliderPaint(value: value, mark: nil, scheme: .dark)
            for edge in [0.0, 2.0] {
                let marked = try sliderPaint(value: value, mark: edge, scheme: .dark)
                let sameSize = marked.pixelsWide == base.pixelsWide && marked.pixelsHigh == base.pixelsHigh
                try #require(sameSize)
                let allMatch = (0..<base.pixelsHigh).allSatisfy { y in
                    (0..<base.pixelsWide).allSatisfy { x in devicePixel(marked, x, y) == devicePixel(base, x, y) }
                }
                #expect(allMatch, "every device pixel, including both extreme columns; edge \(edge), value \(value)")
            }
        }
    }

    @Test func selectedSubtitleMatchesTheSecondaryOverrideAndPlayingTitleIsEmphasizedWithoutAFill() throws {
        let title = "Playback preferences and controls"
        func row(_ selected: Bool, _ playing: Bool) -> FlayerRow<EmptyView> {
            FlayerRow(title: title, subtitle: "Output", isSelected: selected, isPlaying: playing) {}
        }
        let area = CGRect(x: 0, y: 0, width: 260, height: 44)
        func rendering(_ view: FlayerRow<EmptyView>) throws -> [CGFloat] {
            samples(try hosted(view, width: area.width, height: area.height, inspect: bitmap), in: area)
        }
        let normal = try rendering(row(false, false))
        let normalSecondary = try rendering(row(false, false).secondarySubtitle())
        let selected = try rendering(row(true, false))
        let selectedSecondary = try rendering(row(true, false).secondarySubtitle())
        #expect(normal != normalSecondary, "the two subtitle colours are distinguishable")
        #expect(selected == selectedSecondary, "a selected subtitle already has secondary paint")
        let playing = try rendering(row(false, true))
        #expect(playing != normal, "with no symbol, the title still marks the playing row")
        let background = 22 * 260 + 252
        #expect(playing[background] == normal[background] && selected[background] != playing[background])
        let selectedWidth = fitting(row(true, false)).width
        #expect(fitting(row(false, true)).width == selectedWidth && selectedWidth != fitting(row(false, false)).width,
                "the playing title has the same advance as the semibold selected title")
    }

    @Test func trailingPillGlyphAddsItsOwnWidthAndGapWithoutDisplacingReservationsOrMinimum() {
        let long = "Weitere Einstellungen", short = "Optionen", symbol = "chevron.down"
        func pill(_ title: String, glyph: String? = nil, reserved: [String] = [], minimum: CGFloat? = nil) -> FlayerPillButton {
            FlayerPillButton(title: title, trailingSymbol: glyph, reservedTitles: reserved, minWidth: minimum, truncationMode: .middle) {}
        }
        let plain = fitting(pill(long)), marked = fitting(pill(long, glyph: symbol))
        let glyph = fitting(Image(systemName: symbol).font(.flayerGlyph(9, weight: .semibold))).width
        #expect(abs(marked.width - plain.width - glyph - FlayerSpace.gap) <= 1)
        #expect(marked.height == plain.height)
        #expect(fitting(pill(short, glyph: symbol, reserved: [long])) == marked)
        #expect(fitting(pill(short, glyph: symbol, minimum: 240)).width == 240)
    }

    @Test func busyReplacesOnlyTheIconInsideBothEmptyStateSquares() throws {
        for scale in [FlayerEmptyState.Scale.small, .large] {
            func draw(_ busy: Bool) throws -> (CGRect, [CGFloat], Bool) {
                var tile: CGRect?
                let state = FlayerEmptyState(symbol: "square.fill", title: "Library", message: "No items", scale: scale, isBusy: busy)
                    .environment(\.flayerLayoutProbe) { name, frame in if name == "emptyState.tile" { tile = frame } }
                return try hosted(state, width: 500, height: 330) { host in
                    let frame = try #require(tile)
                    let image = try bitmap(host)
                    @MainActor func hasSpinner(_ v: NSView) -> Bool { v is NSProgressIndicator || v.subviews.contains(where: hasSpinner) }
                    return (frame, samples(image, in: frame.insetBy(dx: 5, dy: 5)), hasSpinner(host))
                }
            }
            let idle = try draw(false), busy = try draw(true)
            #expect(idle.0 == busy.0 && idle.0.width == (scale == .large ? 56 : 38))
            #expect(idle.1 != busy.1, "the idle glyph has been replaced, not overlaid with another copy")
            let range = (busy.1.max() ?? 0) - (busy.1.min() ?? 0)
            #expect(busy.2 || range > 0.05, "the busy tile contains an indicator, not an empty plate")
        }
    }

    private struct AX {
        let role: NSAccessibility.Role?
        let label: String
        let title: String
        let help: String
        func names(_ text: String) -> Bool { label == text || title == text }
    }

    private func accessibility(_ host: NSView) -> [AX] {
        guard let window = host.window else { return [] }
        var seen = Set<ObjectIdentifier>(), result: [AX] = []
        func visit(_ object: Any, depth: Int = 0) {
            guard depth < 20, let node = object as? NSAccessibilityProtocol,
                  seen.insert(ObjectIdentifier(node as AnyObject)).inserted else { return }
            result.append(AX(role: node.accessibilityRole(), label: node.accessibilityLabel() ?? "",
                             title: node.accessibilityTitle() ?? "", help: node.accessibilityHelp() ?? ""))
            for child in node.accessibilityChildren() ?? [] { visit(child, depth: depth + 1) }
            for child in node.accessibilityChildrenInNavigationOrder() ?? [] { visit(child, depth: depth + 1) }
        }
        // SwiftUI may vend lazy virtual AX nodes on a hit, not as children of the NSHostingView.
        // Query only this isolated, never-visible window, in its on-screen coordinate space.
        for x in [0.10, 0.35, 0.65, 0.90] {
            for y in [0.20, 0.50, 0.80] {
                let point = NSPoint(x: x * host.bounds.width, y: y * host.bounds.height)
                let global = window.convertPoint(toScreen: host.convert(point, to: nil))
                if let hit = host.accessibilityHitTest(global) as? NSAccessibilityProtocol {
                    visit(hit)
                    if let parent = hit.accessibilityParent() { visit(parent) }
                }
            }
        }
        visit(host)
        visit(window)
        return result
    }

    @Test func settingsActionRowWrapsAtNarrowWidthsWithoutOwnVerticalInsets() throws {
        let title = "Library storage", hint = "Folder for downloaded files", button = "Ordner auswählen"
        func row(_ subtitle: String?, _ value: String?) -> some View {
            FlayerSettingsActionRow(title: title, subtitle: subtitle, value: value) { SettingsButton(button) {} }
        }
        let plain = fitting(row(nil, nil), width: 600)
        #expect(plain.height == fitting(SettingsButton(button) {}).height, "no second set of form insets")
        let wide = fitting(row(hint, "256 MB"), width: 600)
        let narrow = fitting(row(hint, "256 MB"), width: 180)
        #expect(wide.height > plain.height && narrow.height >= wide.height + FlayerMetrics.chipHeight)
    }

    @Test(.disabled("SwiftUI supplies no AX children in the headless host after walking children and their navigation order and hit-testing a keyable offscreen window. In the packaged app, verify that the settings container speaks its title and hint and its button is a separate element."))
    func settingsActionRowExposesItsNamedContainerAndIndependentButton() {
        let title = "Library storage", hint = "Folder for downloaded files", button = "Ordner auswählen"
        let row = FlayerSettingsActionRow(title: title, subtitle: hint, value: "256 MB") { SettingsButton(button) {} }
        let narrow = fitting(row, width: 180)
        let entries = hosted(row, width: 180, height: narrow.height, inspectAccessibility: true) { accessibility($0) }
        #expect(entries.contains { $0.names(title) && $0.help == hint && $0.role != .button }, "Offscreen AX entries: \(entries)")
        #expect(entries.filter { $0.role == .button && $0.names(button) }.count == 1)
    }

    @Test func settingsActionRowValueUsesDisabledInkInBothLayouts() throws {
        let value = "256 MB"
        let controlWidth: CGFloat = 72
        let controlHeight = FlayerMetrics.chipHeight
        let row = FlayerSettingsActionRow(title: "Library folder and storage location", value: value) {
            // The value is the only paint in its sampled rectangle; this control still takes layout space.
            Color.clear.frame(width: controlWidth, height: controlHeight)
        }
        let wide: CGFloat = 520, narrow: CGFloat = 180
        let inlineHeight = fitting(row, width: wide).height
        let stackedHeight = fitting(row, width: narrow).height
        #expect(stackedHeight >= inlineHeight + FlayerSpace.xs, "the two fixtures exercise inline and stacked forms")
        for scheme in [ColorScheme.light, .dark] {
            func ink(_ rep: NSBitmapImageRep, _ area: CGRect) throws -> CGFloat {
                let readings = samples(rep, in: area).filter { $0.isFinite }
                return try #require(scheme == .light ? readings.min() : readings.max())
            }
            func reference(_ style: FlayerToken, disabled: Bool) throws -> CGFloat {
                let area = CGRect(x: 0, y: 0, width: 100, height: 30)
                let glyphs = Text(verbatim: value).foregroundStyle(style).disabled(disabled)
                let rep = try hosted(glyphs, width: area.width, height: area.height, scheme: scheme, inspect: bitmap)
                return try ink(rep, area)
            }
            let secondary = try reference(FlayerPalette.textSecondary, disabled: false)
            let tertiary = try reference(FlayerPalette.textTertiary, disabled: true)
            #expect(abs(secondary - tertiary) > 0.03, "the actual palette swatches must have distinguishable ink")
            for (width, height) in [(wide, inlineHeight), (narrow, stackedHeight)] {
                let area = CGRect(x: width == wide ? width - controlWidth - 100 : 0,
                                  y: height - controlHeight, width: 96, height: controlHeight)
                let enabled = try ink(hosted(row, width: width, height: height, scheme: scheme, inspect: bitmap), area)
                let disabled = try ink(hosted(row.disabled(true), width: width, height: height, scheme: scheme, inspect: bitmap), area)
                #expect(abs(enabled - secondary) < 0.035 && abs(disabled - tertiary) < 0.035,
                        "\(scheme) \(width) pt: value ink \(enabled) → \(disabled), expected \(secondary) → \(tertiary)")
                #expect(abs(enabled - secondary) < abs(enabled - tertiary)
                        && abs(disabled - tertiary) < abs(disabled - secondary),
                        "each value must be consistently closer to its own palette reference in the \(scheme) \(width) pt layout")
            }
        }
    }

    @Test func paneSmartPlaylistAndTopChromeAlignOnTheirOwnContentEdges() throws {
        let bounds = TranslateSheetLayout.verticalBounds(windowWidth: 900, windowHeight: 600, hasMedia: true, inspectorWidth: 0)
        #expect(bounds.topLimit == FlayerMetrics.topBarTopInset + 40 + FlayerSpace.lg)
        var title: CGRect?
        let panel = UtilityPanelPage(title: "Options") { Text("Control") }
            .environment(\.flayerLayoutProbe) { name, frame in if name == "utility.title" { title = frame } }
        hosted(panel, width: 560, height: 300) { _ in }
        #expect(try #require(title).minX == 30)
        let data = SmartPlaylistWindowData(scopes: [], scope: "local", summaries: [], selected: nil, results: .empty,
                                           historyOn: true, status: nil, forcedHover: nil)
        // The window is the room's: white words on a dark ground.
        let window = RoomToolWindow(stage: nil) { SmartPlaylistWindowView(data: data) }
            .environment(\.flayerSnapshot, FlayerSnapshotContext(standInGlass: true))
        let panelImage = try hosted(window, width: 640, height: 350, scheme: .dark, inspect: bitmap)
        let firstInk = (0..<80).first { x in
            (21..<48).contains { y in rgb(panelImage, x: CGFloat(x), y: CGFloat(y)).r > 0.7 }
        }
        #expect((27...31).contains(try #require(firstInk)), "title ink begins at the tool window's 28-pt side margin")
    }

    private func sheet(_ bottom: CGFloat = FlayerSpace.xl, close: Bool = true) -> some View {
        FlayerSheet(title: "Lines", symbol: "list.bullet", bottomInset: bottom, showsCloseButton: close, onClose: {}) {
            Text("Output")
        }
    }

    @Test func sectionTitleStyleAndSheetBottomInsetApplyToTheShippedViews() {
        let regular = fitting(VodSectionHeading(title: "Lines"))
        #expect(regular == fitting(VodSectionHeading(title: "Lines", titleStyle: .sectionTitle)))
        #expect(regular.height > fitting(VodSectionHeading(title: "Lines", titleStyle: .cardTitle)).height)
        let standard = FlayerSheet(title: "Lines", symbol: "list.bullet", onClose: {}) { Text("Output") }
        let size = fitting(standard)
        #expect(size == fitting(sheet()))
        #expect(size.height - fitting(sheet(FlayerSpace.xs)).height == FlayerSpace.xl - FlayerSpace.xs)
    }

    @Test(.disabled("SwiftUI supplies no AX children in the headless host after walking children and their navigation order and hit-testing a keyable offscreen window. In the packaged app, verify that the sheet close button is available by default and absent with showsCloseButton: false."))
    func sheetCloseButtonIsAccessibleOnlyWhenShown() {
        let standard = FlayerSheet(title: "Lines", symbol: "list.bullet", onClose: {}) { Text("Output") }
        let size = fitting(standard)
        let closeName = FL("关闭", context: "close")
        let present = hosted(standard, width: size.width, height: size.height, inspectAccessibility: true) { accessibility($0) }
        let absent = hosted(sheet(close: false), width: size.width, height: size.height, inspectAccessibility: true) { accessibility($0) }
        #expect(present.contains { $0.role == .button && $0.names(closeName) }, "Offscreen AX entries: \(present)")
        #expect(!absent.contains { $0.role == .button && $0.names(closeName) })
    }
}
