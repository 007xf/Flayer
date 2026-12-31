import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Flayer

/// 界面文字大小: the standard size is exactly today's type ramp; other sizes scale every
/// interface surface except subtitles, danmaku and the settings window.
@Suite("Flayer interface text size")
struct FlayerTextScaleTests {
    @Test func standardSizeKeepsTheSpecifiedTypeRamp() {
        let expected: [FlayerTextStyle: CGFloat] = [.display: 34, .title: 15, .headline: 13, .body: 13, .callout: 12,
                                                    .caption: 11, .micro: 10, .time: 12, .timeLarge: 15, .mono: 11]
        #expect(expected.count == FlayerTextStyle.ramp.count)
        for style in FlayerTextStyle.ramp {
            #expect(style.pointSize(scale: FlayerTextSize.standard.scale) == expected[style], "\(style)")
        }
        #expect(FlayerTextSize.allCases.map(\.title) == ["较小", "标准", "大", "更大", "特大"])
        #expect(FlayerPreferences().interfaceTextSize == .standard)
    }

    /// Pixel identity at the standard size: the scaled fonts are the very fonts the views used before.
    @Test func standardSizeBuildsTheSameFontsAsBefore() {
        #expect(FlayerTextStyle.display.font(scale: 1) == Font.system(size: 34, weight: .bold, design: .rounded))
        #expect(FlayerTextStyle.title.font(scale: 1) == Font.system(size: 15, weight: .semibold))
        #expect(FlayerTextStyle.headline.font(scale: 1) == Font.system(size: 13, weight: .semibold))
        #expect(FlayerTextStyle.body.font(scale: 1) == Font.system(size: 13, weight: .regular))
        #expect(FlayerTextStyle.callout.font(scale: 1) == Font.system(size: 12, weight: .regular))
        #expect(FlayerTextStyle.caption.font(scale: 1) == Font.system(size: 11, weight: .medium))
        #expect(FlayerTextStyle.micro.font(scale: 1) == Font.system(size: 10, weight: .semibold))
        #expect(FlayerTextStyle.time.font(scale: 1) == Font.system(size: 12, weight: .medium, design: .rounded).monospacedDigit())
        #expect(FlayerTextStyle.timeLarge.font(scale: 1) == Font.system(size: 15, weight: .semibold, design: .rounded).monospacedDigit())
        #expect(FlayerTextStyle.mono.font(scale: 1) == Font.system(size: 11, weight: .regular, design: .monospaced))
        // Raw sizes, system text styles and fixed glyphs.
        #expect(FlayerFontSpec(size: 22, weight: .medium).font(scale: 1) == Font.system(size: 22, weight: .medium))
        #expect(FlayerFontSpec(size: 15).font(scale: 1) == Font.system(size: 15))
        #expect(FlayerFontSpec(size: 28, weight: .bold, design: .rounded).font(scale: 1) == Font.system(size: 28, weight: .bold, design: .rounded))
        #expect(FlayerFontSpec(size: 11, monospacedDigits: true).font(scale: 1) == Font.system(size: 11).monospacedDigit())
        #expect(FlayerFontSpec(size: 10, textStyle: .caption).font(scale: 1) == Font.caption)
        #expect(FlayerFontSpec(size: 12, textStyle: .callout).font(scale: 1) == Font.callout)
        #expect(FlayerFontSpec(size: 10, textStyle: .caption).font(scale: 1.5) == Font.system(size: 15))
        #expect(Font.flayerGlyph(14, weight: .semibold) == Font.system(size: 14, weight: .semibold))
        // Fractional glyph sizes (icon buttons use size × 0.46) stay unrounded at the standard size.
        #expect(FlayerTextStyle.scaledSize(14.72, scale: 1) == 14.72)
    }

    @Test func everyStyleGrowsWithEachStep() {
        for style in FlayerTextStyle.allCases {
            let sizes = FlayerTextSize.allCases.map { style.pointSize(scale: $0.scale) }
            #expect(zip(sizes, sizes.dropFirst()).allSatisfy { $0 < $1 }, "\(style): \(sizes)")
            #expect(style.pointSize(scale: FlayerTextSize.largest.scale) == (style.baseSize * 1.5 * 2).rounded() / 2)
            for size in FlayerTextSize.allCases {
                let points = style.pointSize(scale: size.scale)
                #expect((points * 2).rounded() == points * 2, "half-point grid")
                #expect(NSFont.systemFont(ofSize: points).pointSize == points)
            }
        }
        #expect(FlayerTextStyle.body.pointSize(scale: FlayerTextSize.largest.scale) == 19.5)
        #expect(FlayerTextStyle.body.pointSize(scale: FlayerTextSize.small.scale) == 11.5)
    }

    @Test func scaleIsClampedAndFollowsALargerSystemTextSize() {
        #expect(FlayerTextStyle.clamp(5) == 1.6)
        #expect(FlayerTextStyle.clamp(0) == 0.8)
        #expect(FlayerTextStyle.clamp(1.15) == 1.15)
        #expect(FlayerTextSize.effectiveScale(.standard) == 1)
        #expect(FlayerTextSize.effectiveScale(.large, dynamicType: .large) == 1.15)
        #expect(FlayerTextSize.effectiveScale(.standard, dynamicType: .xLarge) == 1.1)
        #expect(FlayerTextSize.effectiveScale(.standard, dynamicType: .accessibility2) == 1.2)
        #expect(FlayerTextSize.effectiveScale(.largest, dynamicType: .xxxLarge) == 1.6, "clamped")
        #expect(FlayerTextSize.effectiveScale(.small, dynamicType: .xSmall) == 0.9)
    }

    @Test func menuStepsStopAtTheEnds() {
        #expect(FlayerTextSize.standard.stepped(1) == .large)
        #expect(FlayerTextSize.standard.stepped(-1) == .small)
        #expect(FlayerTextSize.largest.stepped(1) == .largest)
        #expect(FlayerTextSize.small.stepped(-1) == .small)
    }

    @Test func fixedWidthSurfacesWidenALittle() {
        #expect(FlayerMetrics.inspectorWidth(scale: 1) == 348)
        #expect(FlayerMetrics.inspectorWidth(scale: 0.9) == 348, "smaller text keeps the width")
        #expect(abs(FlayerMetrics.inspectorWidth(scale: 1.15) - 348 * 1.15) < 0.001)
        #expect(FlayerMetrics.inspectorWidth(scale: 1.5) == 435)
        #expect(FlayerMetrics.widened(480, scale: 1) == 480)
    }

    @Test func preferencesDecodeTheTextSizeTolerantly() throws {
        let missing = try JSONDecoder().decode(FlayerPreferences.self, from: Data(#"{"seekStepShort":12}"#.utf8))
        #expect(missing.interfaceTextSize == .standard && missing.seekStepShort == 12)
        let unknown = try JSONDecoder().decode(FlayerPreferences.self, from: Data(#"{"interfaceTextSize":"huge","seekStepShort":7}"#.utf8))
        #expect(unknown.interfaceTextSize == .standard && unknown.seekStepShort == 7)
        let largest = try JSONDecoder().decode(FlayerPreferences.self, from: Data(#"{"interfaceTextSize":"largest"}"#.utf8))
        #expect(largest.interfaceTextSize == .largest)
        var prefs = FlayerPreferences()
        prefs.interfaceTextSize = .larger
        let decoded = try JSONDecoder().decode(FlayerPreferences.self, from: JSONEncoder().encode(prefs))
        #expect(decoded == prefs && decoded.interfaceTextSize == .larger)
    }

    @Test func reduceMotionTurnsMovesAndScalesIntoFades() {
        let kinds: [FlayerMotion.TransitionKind] = [.move(.trailing), .move(.top), .scale(0.96), .scale(0.96, anchor: .topLeading)]
        for kind in kinds {
            #expect(FlayerMotion.resolvedKind(kind, reduceMotion: true) == .fade)
            #expect(FlayerMotion.resolvedKind(kind, reduceMotion: false) == kind)
        }
        #expect(FlayerMotion.resolvedKind(.fade, reduceMotion: false) == .fade)
    }
}

/// Fixed heights became minimum heights: identical at the standard size, growing with larger text.
@Suite("Flayer text size layout", .serialized)
@MainActor struct FlayerTextScaleLayoutTests {
    private func height<V: View>(_ view: V, scale: CGFloat) -> CGFloat {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: view.environment(\.flayerTextScale, scale).environment(\.colorScheme, .dark))
        host.layoutSubtreeIfNeeded()
        return host.fittingSize.height
    }

    @Test func pillButtonKeepsItsHeightAndGrows() {
        let button = FlayerPillButton(title: "在直播浏览器中登录", symbol: "person.crop.circle", style: .secondary) {}
        // Regular is 34 high (it was 30 before the one button family).
        #expect(height(button, scale: 1) == 34)
        #expect(height(FlayerPillButton(title: "停止", style: .ghost) {}, scale: 1) == 34)
        #expect(height(button, scale: 0.9) == 34)
        #expect(height(button, scale: 1.5) > 34)
        // Compact is 26 high, for dense places.
        let compact = FlayerPillButton(title: "在线字幕", symbol: "magnifyingglass", style: .secondary, size: .compact) {}
        #expect(height(compact, scale: 1) == 26)
        #expect(height(compact, scale: 0.9) == 26)
        #expect(height(compact, scale: 1.5) > 26)
    }

    @Test func badgeKeepsItsHeightAndGrows() {
        let badge = FlayerBadge(text: "硬解", tone: .success)
        #expect(height(badge, scale: 1) == 18)
        #expect(height(FlayerBadge(text: "4K 2160p"), scale: 1) == 18)
        #expect(height(FlayerBadge(text: "1.2万", symbol: "person.2.fill"), scale: 1) == 18)
        #expect(height(badge, scale: 1.5) > 18)
    }

    @Test func segmentedControlKeepsItsHeightAndGrows() {
        let items = [FlayerSegmentItem(value: 0, title: "mpv（推荐）"), FlayerSegmentItem(value: 1, title: "系统 AVFoundation")]
        let control = FlayerSegmented(selection: .constant(0), items: items).frame(width: 300)
        // 26 high plus the 2 pt inset on each side.
        #expect(height(control, scale: 1) == 30)
        #expect(height(control, scale: 1.5) > 30)
        let tabs = FlayerInspectorTab.allCases.map { FlayerSegmentItem(value: $0, title: $0.title, symbol: $0.symbol) }
        #expect(height(FlayerSegmented(selection: .constant(FlayerInspectorTab.playlist), items: tabs, compact: true).frame(width: 320), scale: 1) == 30)
    }

    @Test func osdKeepsItsHeightAndGrowsForLongMessages() {
        let volume = OSDView(item: FlayerOSDItem(symbol: "speaker.wave.2.fill", text: "音量 50%", level: 0.5))
        #expect(height(volume, scale: 1) == 36)
        #expect(height(volume, scale: 1.5) >= 36)
        let long = OSDView(item: FlayerOSDItem(symbol: "exclamationmark.triangle", text: String(repeating: "无法连接到直播服务器，请检查网络后重试。", count: 4)))
            .frame(width: 360)
        #expect(height(long, scale: 1.5) > 36)
    }

    @Test func textFieldAndChipsKeepTheirHeights() {
        let field = FlayerTextField(placeholder: "媒体地址、播放列表或视频网页", text: .constant(""))
        // The main input of a sheet is 34 high (it was 36); a search field is compact, 30 (a compact field was 28).
        #expect(height(field, scale: 1) == 34)
        #expect(height(field, scale: 1.5) >= 34)
        let search = FlayerField(placeholder: "搜索", text: .constant(""), style: .search)
        #expect(height(search, scale: 1) == 30)
        #expect(height(search, scale: 1.5) >= 30)
        #expect(height(FlayerField(placeholder: "名称", text: .constant(""), minHeight: FlayerMetrics.compactFieldHeight), scale: 1) == 30)
        let chips = FlowChips(items: [("哔哩哔哩", 0xFB7299), ("斗鱼", 0xFF7700)])
        // The platforms are words without a capsule (which was 26 high): one line of text.
        #expect(height(chips, scale: 1) == 16)
        #expect(height(chips, scale: 1.5) == 24)
    }

    /// By its type alone, whatever is typed and whatever the system's field says of itself.
    @Test func aFieldIsOneLineOfItsTypeHigh() {
        for (scale, line) in [(CGFloat(1), CGFloat(16)), (FlayerTextSize.largest.scale, 23)] {
            #expect(FlayerFit.lineHeight(FlayerFit.nsFont(spec: FlayerFontSpec(size: FlayerTextStyle.body.baseSize), scale: scale)) == line)
            for text in ["", "a", "夸克网盘", "ไทยกู้", "Ǻ̂g"] {
                for isSecure in [false, true] {
                    let field = FlayerField(placeholder: "名称", text: .constant(text), isSecure: isSecure, minHeight: 0)
                    #expect(height(field, scale: scale) == line + FlayerSpace.xs * 2, "\(text) \(isSecure) at \(scale)")
                }
            }
        }
    }

    /// The system's field itself, not only the room it is given: SwiftUI now and then lays it out with the line height of another
    /// size of text, and the letters are then cut off or sit too high.
    @Test func theFieldInsideIsOneLineHighAlsoWhenTheSystemWasWrong() throws {
        for scale in [CGFloat(1), FlayerTextSize.largest.scale] {
            let stage = FieldStage(scale: scale)
            #expect(try stage.field().frame.height == stage.line)
        }
        let fault = try #require(WrongLineHeight()); defer { fault.end() }
        let stage = FieldStage(scale: FieldStage.unusedScales[0])
        #expect(fault.told == 1, "SwiftUI was told a wrong height")
        #expect(try stage.field().frame.height == stage.line)
    }

    /// Seen without any help from a test: three new fields in a row were as wrong as the first.
    @Test func aWrongHeightThatStaysWithTheFontIsLeftBehindWithIt() throws {
        let scale = FieldStage.unusedScales[4], size = FlayerTextStyle.scaledSize(FlayerTextStyle.body.baseSize, scale: scale)
        let fault = try #require(WrongLineHeight(ofSize: size)); defer { fault.end() }
        let stage = FieldStage(scale: scale), field = try stage.field()
        #expect(fault.told > 0, "SwiftUI was told a wrong height")
        #expect(field.frame.height == stage.line)
        let font = try #require(field.font)
        #expect(font.pointSize != size && abs(font.pointSize - size) < 0.02 && FlayerFit.lineHeight(font) == stage.line, "\(font.pointSize)")
    }

    /// The system measures a password field in another way: it is a point higher at some sizes, and always right.
    @Test func aPasswordFieldIsNeverMadeAgain() throws {
        let stage = FieldStage(scale: 1, isSecure: true), before = try stage.field()
        stage.model.scale = FlayerTextSize.largest.scale; stage.settle()
        #expect(before.frame.height == before.intrinsicContentSize.height && before.frame.height != stage.line)
        #expect(try stage.field() === before)
    }

    @Test func aFieldOfAnotherHeightIsMadeAgainAtMostThreeTimes() {
        let remake = FlayerFieldRemake()
        remake.see(.init(height: 16, line: 16)); remake.see(.init(height: 16.4, line: 16))
        #expect(remake.count == 0)
        for _ in 0..<5 { remake.see(.init(height: 23, line: 16)) }
        #expect(remake.count == 3)
        remake.see(.init(height: 16, line: 23))
        #expect(remake.count == 4, "another size of text starts afresh")
        remake.see(.init(height: 23, line: 23))
        for _ in 0..<5 { remake.see(.init(height: 16, line: 23)) }
        #expect(remake.count == 7, "and so does a field that was right")
        remake.see(.init(height: 23, line: 16, isEditing: true))
        #expect(remake.count == 7)
    }

    /// A new field would lose the insertion point and what an input method is composing.
    @Test func aFieldBeingEditedIsMadeAgainOnlyAfterwards() async throws {
        let stage = FieldStage(scale: 1), before = try stage.field()
        #expect(stage.window.makeFirstResponder(before)); stage.settle()
        #expect(before.currentEditor() != nil)

        let fault = try #require(WrongLineHeight()); defer { fault.end() }
        stage.model.scale = FieldStage.unusedScales[1]; stage.settle()
        #expect(fault.told == 1)
        #expect(try stage.field() === before && before.currentEditor() != nil, "it is still being edited")

        #expect(stage.window.makeFirstResponder(nil)); stage.settle()
        #expect(try stage.field() !== before)
        #expect(try stage.field().frame.height == stage.line)
        #expect(await !stage.settle { stage.window.firstResponder is NSTextView }, "it does not call the keyboard back")
    }

    /// The page asks once. When the field is made again in the same pass, the new one has to be asked too.
    @Test func aFieldMadeAgainWhileTheKeyboardIsOnItsWayGetsIt() async throws {
        let stage = FieldStage(scale: 1), before = try stage.field()
        let fault = try #require(WrongLineHeight(times: 3)); defer { fault.end() }
        stage.model.scale = FieldStage.unusedScales[2]; stage.model.focusRequest += 1
        #expect(await stage.settle { stage.window.firstResponder is NSTextView }, "the keyboard is in the field")
        #expect(fault.told > 0)
        let field = try stage.field()
        #expect(field !== before && field.currentEditor() != nil && field.frame.height == stage.line)
    }

    /// Only a request that is still open counts: a field that is made again later leaves the keyboard where it is.
    @Test func aFieldMadeAgainAfterTheKeyboardLeftDoesNotTakeItBack() async throws {
        let stage = FieldStage(scale: 1), before = try stage.field()
        stage.model.focusRequest += 1
        #expect(await stage.settle { before.currentEditor() != nil })
        #expect(stage.window.makeFirstResponder(nil)); stage.settle()

        let fault = try #require(WrongLineHeight()); defer { fault.end() }
        stage.model.scale = FieldStage.unusedScales[3]
        #expect(await stage.settle { (try? stage.field()) !== before }, "it is made again")
        #expect(await !stage.settle { stage.window.firstResponder is NSTextView })
    }

    /// ⌘F in a search field that already has the keyboard: there is nothing on its way that a new field would have to be given.
    @Test func aRequestInAFieldThatHasTheKeyboardIsNotKeptForANewOne() async throws {
        let stage = FieldStage(scale: 1), before = try stage.field()
        stage.model.focusRequest += 1
        #expect(await stage.settle { before.currentEditor() != nil })
        stage.model.focusRequest += 1; stage.settle()
        #expect(stage.window.makeFirstResponder(nil)); stage.settle()

        let fault = try #require(WrongLineHeight()); defer { fault.end() }
        stage.model.scale = FieldStage.unusedScales[5]
        #expect(await stage.settle { (try? stage.field()) !== before }, "it is made again")
        #expect(await !stage.settle { stage.window.firstResponder is NSTextView })
    }

    /// Nobody asked for the keyboard here: somebody clicked into the field just as it was made again.
    @Test(arguments: [1, 3]) func aFieldClickedIntoJustAsItIsMadeAgainKeepsTheKeyboard(wrongAnswers: Int) async throws {
        let stage = FieldStage(scale: 1), before = try stage.field()
        let fault = try #require(WrongLineHeight(times: wrongAnswers)); defer { fault.end() }
        stage.model.scale = FieldStage.unusedScales[wrongAnswers == 1 ? 6 : 7]
        #expect(stage.window.makeFirstResponder(before))
        #expect(await stage.settle { (try? stage.field()) !== before }, "it is made again")
        #expect(await stage.settle { stage.window.firstResponder is NSTextView }, "the keyboard is in the field")
        let field = try stage.field()
        #expect(field.currentEditor() != nil && field.frame.height == stage.line)
    }

    @Test func aRequestForTheKeyboardIsForgottenOnceItArrivedOrAfterAWhile() {
        let remake = FlayerFieldRemake(), now = Date()
        #expect(!remake.awaitsKeyboard(at: now))
        remake.keyboardAsked(at: now)
        #expect(remake.awaitsKeyboard(at: now.addingTimeInterval(0.5)) && !remake.awaitsKeyboard(at: now.addingTimeInterval(FlayerFieldRemake.keyboardWait)))
        remake.keyboardArrived()
        #expect(!remake.awaitsKeyboard(at: now))
    }

    @Test func transportRowsFitAtTheLargestSize() {
        // The transport stays 96 pt: the time row is 22 pt and the menu labels have 32 pt.
        let scale = FlayerTextSize.largest.scale
        #expect(height(Text("01:23:45").flayerFont(.time), scale: scale) <= 22)
        #expect(height(Text("-01:23:45").flayerFont(.time), scale: scale) <= 22)
        #expect(height(Text("1.25×").flayerFont(.caption), scale: scale) <= 32)
        #expect(height(Text("第 3 章 · 片尾").flayerFont(.caption), scale: scale) <= 32)
    }
}

/// A `FlayerField` laid out in a window that is not shown.
@MainActor private final class FieldStage {
    final class Model: ObservableObject {
        @Published var scale: CGFloat
        @Published var focusRequest = 0
        init(scale: CGFloat) { self.scale = scale }
    }
    private struct Page: View {
        @ObservedObject var model: Model
        let isSecure: Bool
        var body: some View {
            FlayerField(placeholder: "名称", text: .constant("夸克Ágjy"), isSecure: isSecure, focusRequest: model.focusRequest)
                .environment(\.flayerTextScale, model.scale)
        }
    }

    /// SwiftUI does not ask for the line height of a size that another field on the screen has: no other test uses these.
    static let unusedScales: [CGFloat] = [1.42, 1.46, 1.34, 1.58, 1.54, 1.27, 1.04, 1.19]

    let model: Model, window: NSWindow
    var line: CGFloat { FlayerFit.lineHeight(FlayerFit.nsFont(spec: FlayerFontSpec(size: FlayerTextStyle.body.baseSize), scale: model.scale)) }

    init(scale: CGFloat, isSecure: Bool = false) {
        model = Model(scale: scale)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 80), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Page(model: model, isSecure: isSecure))
        settle()
    }

    func settle() {
        for _ in 0..<4 {
            window.contentView?.layoutSubtreeIfNeeded()
            _ = RunLoop.main.run(mode: .default, before: .distantPast)
        }
    }

    /// Until the condition holds; false when it does not within half a second. It has to be awaited: what the field puts off to the
    /// main queue does not run while a test holds that queue.
    func settle(until condition: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(0.5)
        repeat {
            settle()
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        } while Date() < end
        return false
    }

    func field() throws -> NSTextField {
        func find(_ view: NSView) -> NSTextField? { (view as? NSTextField) ?? view.subviews.lazy.compactMap(find).first }
        return try #require(window.contentView.flatMap(find))
    }
}

/// Answers SwiftUI's next questions about the height of a line with that of another size of text, as it now and then does to itself;
/// with a size, every question about a font of exactly that size.
/// Only SwiftUI is answered so, never `FlayerFit`; ending it puts the system's own answer back.
@MainActor private final class WrongLineHeight {
    private typealias Ask = @convention(c) (AnyObject, Selector, NSFont) -> CGFloat
    private let method: Method, original: IMP
    private(set) var told = 0

    init?(times: Int = 1, ofSize size: CGFloat? = nil) {
        let selector = #selector(NSLayoutManager.defaultLineHeight(for:))
        guard let method = class_getInstanceMethod(NSLayoutManager.self, selector) else { return nil }
        self.method = method; original = method_getImplementation(method)
        let ask = unsafeBitCast(original, to: Ask.self)
        let answer: @convention(block) @Sendable (AnyObject, NSFont) -> CGFloat = { [weak self] manager, font in
            let height = ask(manager, selector, font)
            guard Thread.isMainThread else { return height }
            let isSwiftUI = Thread.callStackReturnAddresses.dropFirst().prefix(3).contains { address in
                var info = Dl_info()
                return dladdr(UnsafeRawPointer(bitPattern: address.uintValue), &info) != 0 && String(cString: info.dli_fname).contains("/SwiftUI")
            }
            return MainActor.assumeIsolated {
                guard let self, isSwiftUI, size.map({ $0 == font.pointSize }) ?? (self.told < times) else { return height }
                self.told += 1
                return height - 6
            }
        }
        method_setImplementation(method, imp_implementationWithBlock(answer))
    }

    func end() { method_setImplementation(method, original) }
}

/// Every Flayer surface follows 界面文字大小: no fixed fonts left in the scaled folders and
/// every hosting root publishes the scale.
@Suite("Flayer text size source guards")
struct FlayerTextScaleSourceGuardTests {
    private let scaledFolders = ["Chrome", "Inspector", "Overlays", "Features", "Panels", "Dialogs", "DesignSystem"]
    /// Subtitles keep their own style size (设置 › 字幕); danmaku draws with NSFont in Window/.
    private let allowed: [(file: String, marker: String)] = [("Chrome/PlayerHUDViews.swift", "style.fontName")]

    @Test func scaledFoldersHaveNoFixedFonts() throws {
        let files = try FlayerFocusSourceGuardTests.sources(in: scaledFolders).filter { $0.name != "DesignSystem/FlayerTokens.swift" }
        #expect(files.count > 10)
        let semantic = [".font(.caption", ".font(.callout", ".font(.body", ".font(.headline", ".font(.title", ".font(.subheadline", ".font(.footnote", ".font(.largeTitle"]
        for file in files {
            for (index, line) in file.text.components(separatedBy: "\n").enumerated() {
                let place = "\(file.name):\(index + 1)"
                #expect(!line.contains(".font(FlayerType."), "\(place): use .flayerFont(_:)")
                if line.contains(".system(size:") {
                    #expect(allowed.contains { $0.file == file.name && line.contains($0.marker) }, "\(place): use .flayerFont(size:) or .flayerGlyph")
                }
                #expect(!semantic.contains { line.contains($0) }, "\(place): use .flayerFont(_:size:)")
            }
        }
    }

    @Test func everyHostingRootPublishesTheTextScale() throws {
        let folders = ["Chrome", "Inspector", "Overlays", "Features", "Panels", "Dialogs", "DesignSystem", "Window", "Settings", "Model"]
        let files = try FlayerFocusSourceGuardTests.sources(in: folders).filter { $0.name != "Settings/FlayerSettingsWindow.swift" }
        var roots = 0
        for file in files {
            for marker in ["NSHostingView(rootView:", "FlayerChromeHostingView(rootView:"] {
                var search = file.text.startIndex..<file.text.endIndex
                while let found = file.text.range(of: marker, range: search) {
                    let call = Self.balancedCall(in: file.text, from: found.upperBound)
                    #expect(call.contains(".flayerTextScaleRoot()"), "\(file.name): hosting root without flayerTextScaleRoot")
                    roots += 1
                    search = found.upperBound..<file.text.endIndex
                }
            }
        }
        #expect(roots >= 6, "player chrome, dialogs, utility panels and three live browser views")
    }

    /// Text from just inside an opening parenthesis to its matching close, skipping string literals.
    private static func balancedCall(in text: String, from start: String.Index) -> String {
        var depth = 1
        var inString = false
        var previous: Character = " "
        var index = start
        while index < text.endIndex, depth > 0 {
            let character = text[index]
            if character == "\"" && previous != "\\" { inString.toggle() }
            if !inString {
                if character == "(" { depth += 1 } else if character == ")" { depth -= 1 }
            }
            previous = character
            index = text.index(after: index)
        }
        return String(text[start..<index])
    }
}
