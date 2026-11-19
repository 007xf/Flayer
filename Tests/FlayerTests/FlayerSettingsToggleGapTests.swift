import AppKit
import SwiftUI
import Testing
@testable import Flayer

/// Round 2c, item A: the label of a settings toggle row keeps `FlayerSpace.lg` before the switch at every pane width, in every
/// language. The native grouped-form row leaves about nine points in a band of widths about twenty points wide; the settings
/// forms apply `SettingsSwitchToggleStyle`, which makes the label wrap one word earlier instead.
@MainActor
@Suite("Settings toggle rows keep a gap before the switch")
struct FlayerSettingsToggleGapTests {
    static let portuguese = "Manter a interface de vídeo para mídia somente de áudio (sem fundo de capa)"
    static let german = "Bei reinen Audiodateien weiterhin die Videooberfläche anzeigen (ohne Cover-Hintergrund)"
    static let russian = "В полноэкранном режиме оставлять под видео место для субтитров и панели управления"
    static let french = "Conserver l'interface vidéo pour les fichiers audio uniquement (sans fond de pochette)"
    static let spanish = "Mantener la interfaz de vídeo para contenido solo de audio (sin fondo de carátula)"

    private struct Row: View {
        let title: String
        let styled: Bool
        var body: some View {
            let form = Form {
                Section("A") { Toggle(title, isOn: .constant(false)) }
            }
            .formStyle(.grouped)
            if styled { form.toggleStyle(SettingsSwitchToggleStyle()) } else { form }
        }
    }

    private func firstSwitch(in view: NSView) -> NSView? {
        if view is NSSwitch { return view }
        for sub in view.subviews { if let found = firstSwitch(in: sub) { return found } }
        return nil
    }

    /// The distance in points from the rightmost label ink to the switch's leading edge at pane width `width`, or nil when the
    /// switch could not be found.
    private func gap(title: String, width: CGFloat, styled: Bool = true, appearance: NSAppearance.Name = .aqua) -> CGFloat? {
        let host = NSHostingView(rootView: Row(title: title, styled: styled).environment(\.colorScheme, appearance == .darkAqua ? .dark : .light))
        host.appearance = NSAppearance(named: appearance)
        host.frame = NSRect(x: 0, y: 0, width: width, height: 260)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        for _ in 0..<3 {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        host.layoutSubtreeIfNeeded()
        guard let toggle = firstSwitch(in: host), let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
        host.cacheDisplay(in: host.bounds, to: rep)
        let scale = CGFloat(rep.pixelsWide) / CGFloat(rep.size.width)
        let frame = host.convert(toggle.bounds, from: toggle)
        let top = host.isFlipped ? frame.minY : host.bounds.height - frame.maxY
        let bottom = host.isFlipped ? frame.maxY : host.bounds.height - frame.minY
        // The switch's own row: from the card top down to the row bottom is wider than the switch, so scan the lines beside it.
        func pixel(_ x: CGFloat, _ y: CGFloat) -> NSColor? {
            rep.colorAt(x: Int(x * scale), y: Int(y * scale))?.usingColorSpace(.sRGB)
        }
        guard let background = pixel(frame.maxX + 3, (top + bottom) / 2) else { return nil }
        func differs(_ c: NSColor) -> Bool {
            abs(c.redComponent - background.redComponent) + abs(c.greenComponent - background.greenComponent)
                + abs(c.blueComponent - background.blueComponent) > 0.25
        }
        var rightmost: CGFloat = -.infinity
        // The label's first line is centred on the switch; a wrapped label's last line may sit lower, so scan the whole card.
        var y = top - 2
        while y < host.bounds.height - 4 {
            var x = frame.minX - 1
            while x > 24 {
                if let c = pixel(x, y), differs(c) { rightmost = max(rightmost, x); break }
                x -= frame.minX - x < 40 ? 0.5 : 1
            }
            y += 1
        }
        return rightmost.isFinite ? frame.minX - rightmost : nil
    }

    @Test func theSwitchIsFoundAndTheMeasureSeesTheLabel() throws {
        let value = try #require(gap(title: Self.portuguese, width: 560))
        #expect(value > 0 && value < 80, "measured \(value)")
    }

    /// The three long rows of the appearance pane, in `language`: the row of the finding and two others that wrap near the switch.
    private func rows(in language: FlayerL10n.Language) -> [String] {
        FlayerL10n.$override.withValue(language) {
            [FL("纯音频时仍显示视频界面（不显示封面背景）"), FL("全屏时给字幕和控制栏让出画面下方空间"), FL("控制栏隐藏时显示时钟与进度")]
        }
    }

    private func assertGap(_ title: String, widths: ClosedRange<Int>, language: String) throws {
        var worst: CGFloat = .infinity
        var at = 0
        for width in widths {
            let value = try #require(gap(title: title, width: CGFloat(width)), "\(language): the switch of \"\(title)\" at \(width) pt")
            if value < worst { worst = value; at = width }
        }
        #expect(worst >= FlayerSpace.lg, "\(language): \"\(title)\" ends \(worst) pt before the switch at a pane width of \(at) pt")
    }

    @Test func theLabelKeepsTheGapInPortugueseAcrossTheOldBands() throws {
        // The native row ended the label about nine points before the switch at 395-397, 414-416, 451-453 and 485-486 pt.
        try assertGap(Self.portuguese, widths: 390...455, language: "pt-BR")
        for title in rows(in: .ptBR).dropFirst() { try assertGap(title, widths: 390...455, language: "pt-BR") }
    }

    @Test func theLabelKeepsTheGapInGermanRussianAndFrench() throws {
        for (language, code) in [(FlayerL10n.Language.de, "de"), (.ru, "ru"), (.fr, "fr")] {
            for title in rows(in: language) { try assertGap(title, widths: 410...475, language: code) }
        }
    }

    @Test func theNativeRowWithoutTheStyleDoesComeCloserThanTheGap() throws {
        // Guards the test itself: the measure must see the old problem, else the sweeps above prove nothing.
        var closest: CGFloat = .infinity
        for width in 390...420 {
            if let value = gap(title: Self.portuguese, width: CGFloat(width), styled: false) { closest = min(closest, value) }
        }
        #expect(closest < FlayerSpace.lg, "the native row's closest gap in the pt-BR band was \(closest)")
    }

    // MARK: Item B

    @Test func theBlockListFieldIsTheDesignFormInChineseAndOutlinedElsewhere() {
        let prompt = FL("逗号或换行分隔；整行写成 /正则/ 按正则匹配")
        for language in [FlayerL10n.Language.zhHans, .zhHant] {
            #expect(!SettingsFieldRow.isOutlinedSideBySide(prompt: prompt, multiline: true, language: language), "\(language.rawValue) keeps the design form")
            #expect(SettingsFieldRow.isOutlinedSideBySide(prompt: nil, multiline: true, language: language), "no placeholder is still outlined (D11)")
        }
        for language in FlayerL10n.Language.allCases where language != .zhHans && language != .zhHant {
            #expect(SettingsFieldRow.isOutlinedSideBySide(prompt: prompt, multiline: true, language: language), "\(language.rawValue) keeps the outline")
        }
        FlayerL10n.$override.withValue(.zhHant) { #expect(!SettingsFieldRow.isOutlinedSideBySide(prompt: prompt, multiline: true)) }
        FlayerL10n.$override.withValue(.ko) { #expect(SettingsFieldRow.isOutlinedSideBySide(prompt: prompt, multiline: true)) }
    }
}
