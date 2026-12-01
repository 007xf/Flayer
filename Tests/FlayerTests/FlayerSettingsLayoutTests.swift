import AppKit
import SwiftUI
import Testing
@testable import Flayer

/// Rules G1-G6 and P1, P4, P12, P13 of the layout spec as they apply to the settings window: the sidebar is as wide as its widest
/// entry, a field row never squeezes its field, the keyboard pane's form keeps room for wrapped hints, the About capsules and the
/// Google notice sheet follow their text.
@MainActor
@Suite("Settings layout in every language")
struct FlayerSettingsLayoutTests {
    private func inLanguage<T>(_ language: FlayerL10n.Language, _ body: () throws -> T) rethrows -> T {
        try FlayerL10n.$override.withValue(language) { try body() }
    }

    private func fitted<V: View>(_ view: V, width: CGFloat) -> CGSize {
        let host = NSHostingView(rootView: view.frame(width: width, alignment: .topLeading))
        return host.fittingSize
    }

    // MARK: Sidebar (P1, G6)

    @Test func sidebarKeepsTheOldWidthsForChineseAndGrowsForLongLanguages() {
        let zh = inLanguage(.zhHans) { FlayerSettingsSidebarMetrics.current }
        #expect(zh.min == 200 && zh.ideal == 220 && zh.max == 300, "Simplified Chinese keeps today's column; the maximum grew from 280 to 300 (D13)")
        for language in [FlayerL10n.Language.de, .ru, .es, .ptBR, .fr] {
            let widths = inLanguage(language) { FlayerSettingsSidebarMetrics.current }
            #expect(widths.ideal > 220, "\(language.rawValue) needs more than the old 220")
            #expect(widths.ideal <= 300 && widths.max >= widths.ideal)
            #expect(widths.min <= widths.ideal)
        }
    }

    @Test func everySidebarTitleFitsOneLineOrTheSecondLineInEveryLanguage() {
        for language in FlayerL10n.Language.allCases {
            inLanguage(language) {
                let widths = FlayerSettingsSidebarMetrics.current
                let text = widths.ideal - FlayerSettingsSidebarMetrics.chrome
                for page in FlayerSettingsPage.all {
                    let lines = FlayerFit.lineCount(page.title, font: FlayerSettingsSidebarMetrics.font, width: text)
                    #expect(lines <= 2, "\(language.rawValue): \(page.title) takes \(lines) lines")
                }
            }
        }
    }

    @Test func sidebarWidthIsTheWidestEntryWithinTheMaximum() {
        let narrow = FlayerSettingsSidebarMetrics.columnWidths(titles: ["A", "B"])
        #expect(narrow.ideal == 220 && narrow.min == 200)
        let wide = FlayerSettingsSidebarMetrics.columnWidths(titles: ["Wiedergabeliste und Mediathek und noch mehr Text hier"])
        #expect(wide.ideal == 300 && wide.max == 300)
        let some = FlayerSettingsSidebarMetrics.columnWidths(titles: ["Lista de reproducción y mediateca"])
        #expect(some.ideal >= ceil(FlayerFit.textWidth("Lista de reproducción y mediateca", font: FlayerSettingsSidebarMetrics.font) + FlayerSettingsSidebarMetrics.chrome) || some.ideal == 300)
        #expect(some.min == some.ideal || some.ideal == 220)
    }

    // MARK: Field rows (P12, G1, G5)

    @Test func aFieldRowGoesStackedWhenTheLabelWouldSqueezeTheField() {
        let russian = "Токен доступа (необязательно, хранится в связке ключей)"
        #expect(!SettingsFieldRow.fitsSideBySide(label: russian, prompt: nil, available: 520))
        #expect(SettingsFieldRow.fitsSideBySide(label: "服务地址", prompt: "https://your-host/translate", available: 520))
        #expect(SettingsFieldRow.fitsSideBySide(label: "Адрес сервера", prompt: nil, available: 520))
    }

    @Test func aLongPlaceholderAsksForMoreRoomUpToACap() {
        let short = SettingsFieldRow.fieldMinimum(prompt: "zh, chi, en")
        let long = SettingsFieldRow.fieldMinimum(prompt: "ja, jpn (оставьте пустым, чтобы сохранить значение файла по умолчанию)")
        #expect(short == SettingsFieldRow.minimumFieldWidth)
        #expect(long == SettingsFieldRow.maximumFieldWidth)
        #expect(SettingsFieldRow.fieldMinimum(prompt: long == 0 ? nil : "x", multiline: true) == SettingsFieldRow.minimumFieldWidth)
    }

    @Test func fieldRowsNeverGrowWiderThanTheirPanelInAnyLanguage() {
        for language in FlayerL10n.Language.allCases {
            inLanguage(language) {
                for width in [340, 420, 560] as [CGFloat] {
                    var text = ""
                    let row = SettingsFieldRow(label: FL("访问令牌（可选，保存在钥匙串）"), text: Binding(get: { text }, set: { text = $0 }),
                                               prompt: FL("ja, jpn（留空保持文件默认）"))
                    #expect(fitted(row, width: width).width <= width + 0.5, "\(language.rawValue) at \(width)")
                    let glossary = SettingsGlossaryAddRow(source: .constant(""), target: .constant("")) {}
                    #expect(fitted(glossary, width: width).width <= width + 0.5, "glossary \(language.rawValue) at \(width)")
                }
            }
        }
    }

    @Test func theStackedFieldRowPutsTheLabelAboveTheField() {
        var text = ""
        let binding = Binding(get: { text }, set: { text = $0 })
        let long = inLanguage(.ru) { SettingsFieldRow(label: FL("访问令牌（可选，保存在钥匙串）"), text: binding) }
        let short = inLanguage(.zhHans) { SettingsFieldRow(label: FL("服务地址"), text: binding) }
        let stackedHeight = fitted(long, width: 320).height
        let sideBySideHeight = fitted(short, width: 520).height
        #expect(stackedHeight > sideBySideHeight, "stacked rows are taller: label line plus field line")
    }

    // MARK: Keyboard pane (P12)

    @Test func theKeyboardFormKeepsItsHeightWhenTheHintsFitAndGrowsWhenTheyWrap() {
        let toggles = ["使用经典默认键位（Ctrl → ⌘，Alt → ⌥）", "停用 Flayer 内置单键快捷键（空格、方向键、F、M 等）", "长按 → / ← 变速播放", "触控板左右轻扫快进快退、捏合缩放画面"]
        let notes = ["按住 → 以 2× 快进，按住 ← 以约 2× 倒放，松开即恢复；轻按仍按步长跳转。", "优先级：菜单栏快捷键 › 自定义快捷键 › 经典键位 › Flayer 内置键位。", "滚轮调节音量；双击画面切换全屏；单击暂停或播放。"]
        #expect(InputPaneLayout.formHeight(paneWidth: 640, toggles: toggles, notes: notes) == FlayerMetrics.settingsKeyListHeight)
        #expect(InputPaneLayout.formHeight(paneWidth: 0, toggles: toggles, notes: notes) == FlayerMetrics.settingsKeyListHeight)
        let spanish = ["Usa la rueda para ajustar el volumen, haz doble clic en el vídeo para alternar la pantalla completa y un clic para reproducir o pausar."]
        let wide = InputPaneLayout.formHeight(paneWidth: 640, toggles: [], notes: spanish)
        let narrow = InputPaneLayout.formHeight(paneWidth: 400, toggles: [], notes: spanish)
        #expect(narrow > wide && wide >= FlayerMetrics.settingsKeyListHeight)
        // Every language of the real texts at the window's smallest pane (720 - 200 sidebar).
        for language in FlayerL10n.Language.allCases {
            inLanguage(language) {
                let height = InputPaneLayout.formHeight(paneWidth: 520, toggles: toggles.map { FlayerL10n.translation(of: $0) ?? $0 }, notes: notes.map { FlayerL10n.translation(of: $0) ?? $0 })
                #expect(height >= FlayerMetrics.settingsKeyListHeight && height < FlayerMetrics.settingsKeyListHeight + 120)
            }
        }
    }

    // MARK: About (P4) and the Google notice (P13)

    @Test func theAboutCapsulesStayInsideTheWindowInEveryLanguage() {
        for language in FlayerL10n.Language.allCases {
            inLanguage(language) {
                let size = fitted(FlayerAboutView(), width: FlayerMetrics.aboutWidth)
                #expect(size.width <= FlayerMetrics.aboutWidth + 0.5, "\(language.rawValue)")
            }
        }
        let zh = inLanguage(.zhHans) { fitted(FlayerAboutView(), width: FlayerMetrics.aboutWidth).height }
        let ru = inLanguage(.ru) { fitted(FlayerAboutView(), width: FlayerMetrics.aboutWidth).height }
        #expect(ru >= zh, "the window grows in height, never in width")
    }

    @Test func theGoogleNoticeSheetGrowsWithItsContentUpToTheScreen() {
        let minimum = FlayerMetrics.accountsNoticeMinHeight
        #expect(AccountsBrowserNoticeView.clampedHeight(10, screenHeight: 900) == minimum)
        #expect(AccountsBrowserNoticeView.clampedHeight(700.2, screenHeight: 900) == 701)
        #expect(AccountsBrowserNoticeView.clampedHeight(850, screenHeight: 1000) == 850)
        #expect(AccountsBrowserNoticeView.clampedHeight(850, screenHeight: 800) == 800 - FlayerMetrics.accountsNoticeScreenMargin)
        #expect(AccountsBrowserNoticeView.clampedHeight(5000, screenHeight: 5000) == FlayerMetrics.accountsNoticeMaxHeight)
        #expect(AccountsBrowserNoticeView.clampedHeight(5000, screenHeight: nil) == FlayerMetrics.accountsNoticeMaxHeight)
    }

    // MARK: Pop-up rows (D16) and field rows that decide together (D5)

    /// Hosts a view in a window of `width` points and lets the layout and the preference state settle.
    private func settled<V: View>(_ view: V, width: CGFloat) -> NSHostingView<AnyView> {
        let host = NSHostingView(rootView: AnyView(view.frame(width: width, alignment: .topLeading).background(Color.white)
            .environment(\.colorScheme, .light)))
        host.frame = NSRect(x: 0, y: 0, width: width, height: 300)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        for _ in 0..<6 {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        }
        host.layoutSubtreeIfNeeded()
        return host
    }

    private let longValues = [(0, "Только выбранный файл"), (1, "Также открыть похожие файлы (из той же серии)"), (2, "Также открыть все файлы из папки")]

    private func popupRowHeight(width: CGFloat, selected: Int = 0, items: [(Int, String)]? = nil) -> CGFloat {
        var value = selected
        let row = SettingsPickerRow(title: "При открытии одного файла", selection: Binding(get: { value }, set: { value = $0 }), items: items ?? longValues)
        return settled(row, width: width).fittingSize.height
    }

    @Test func aPopupRowStacksWhenLabelAndTheWidestValueDoNotFitOnOneRow() {
        let onTheRow = popupRowHeight(width: 760)
        let stacked = popupRowHeight(width: 360)
        #expect(onTheRow < 40, "label and pop-up on one row (\(onTheRow))")
        #expect(stacked > onTheRow + 12, "label above, full-width pop-up below (\(stacked) against \(onTheRow))")
    }

    @Test func thePopupRowsArrangementDoesNotDependOnTheSelection() {
        for width in [360, 760] as [CGFloat] {
            let heights = (0..<3).map { popupRowHeight(width: width, selected: $0) }
            #expect(Set(heights.map { Int($0.rounded()) }).count == 1, "width \(width): \(heights)")
        }
    }

    @Test func aShortChineseValueNeverStacksAtTheNarrowestPane() {
        let items = [(0, "只打开选定的文件"), (1, "同时打开相似文件（同一剧集）"), (2, "同时打开文件夹中全部文件")]
        let narrowest: CGFloat = 520
        #expect(popupRowHeight(width: narrowest, items: items) < 40)
    }

    @Test func fieldRowsOfOneCardStackTogetherWhenOneOfThemMustStack() {
        let long = "Adresse des Übersetzungsdienstes im lokalen Netzwerk (HTTP)"
        func total(grouped: Bool, width: CGFloat) -> CGFloat {
            var a = "", b = ""
            let rows = VStack(spacing: 0) {
                SettingsFieldRow(label: long, text: Binding(get: { a }, set: { a = $0 }), prompt: "https://your-host/translate")
                SettingsFieldRow(label: "Token", text: Binding(get: { b }, set: { b = $0 }), isSecure: true)
            }
            return grouped ? settled(FlayerArrangementGroup { rows }, width: width).fittingSize.height : settled(rows, width: width).fittingSize.height
        }
        let width: CGFloat = 330
        #expect(!SettingsFieldRow.fitsSideBySide(label: long, prompt: "https://your-host/translate", available: width))
        #expect(SettingsFieldRow.fitsSideBySide(label: "Token", prompt: nil, available: width))
        let alone = total(grouped: false, width: width)
        let together = total(grouped: true, width: width)
        #expect(together > alone + 10, "the short row stacks with the long one (\(together) against \(alone))")
        let wide = total(grouped: true, width: 760)
        #expect(wide < together - 20, "both inline when both fit (\(wide))")
    }

    @Test func theRowsOfAGroupStackTogetherInsideAGroupedFormWithoutWideningIt() {
        // A preference does not cross the rows of a grouped form, so the group's decision travels in an object: the two rows of
        // the card stack together at a narrow width, and a stacked card never asks for more width than it is given.
        let long = "Adresse des Übersetzungsdienstes im lokalen Netzwerk (HTTP)"
        func form(width: CGFloat) -> CGSize {
            var a = "", b = ""
            let view = Form {
                Section {
                    FlayerArrangementGroup {
                        SettingsFieldRow(label: long, text: Binding(get: { a }, set: { a = $0 }), prompt: "https://your-host/translate")
                        SettingsFieldRow(label: "Token", text: Binding(get: { b }, set: { b = $0 }), isSecure: true)
                    }
                }
            }.formStyle(.grouped)
            return settled(view, width: width).fittingSize
        }
        let narrow = form(width: 380), wide = form(width: 900)
        #expect(narrow.width <= 380.5 && wide.width <= 900.5, "the form keeps the width it is given (\(narrow), \(wide))")
        #expect(narrow.height > wide.height + 25, "stacked rows are taller than inline rows (\(narrow.height) against \(wide.height))")
    }

    @Test func theTextSizeRowFollowsTheOrderSegmentedPopupStacked() {
        inLanguage(.ru) {
            var size = FlayerTextSize.standard
            @MainActor func height(_ width: CGFloat) -> CGFloat {
                let row = SettingsChoiceRow(label: "x", selection: Binding(get: { size }, set: { size = $0 }),
                                            items: FlayerTextSize.allCases.map { ($0, $0.title) }) { Text("Размер текста интерфейса") }
                return settled(Form { Section { row } }.formStyle(.grouped), width: width).fittingSize.height
            }
            let onTheRow = height(900), stacked = height(330)
            #expect(stacked > onTheRow + 15, "label above, full-width pop-up below at the narrowest width (\(stacked) against \(onTheRow))")
            #expect(height(700) < stacked, "a pop-up on the label's row is taken before the stacked form")
        }
    }

    // MARK: Round 2b: margin titles (E3), field runs and multi-line fields (D11)

    @Test func theFourScreenMarginTitlesAreWholePhrasesInEveryLanguage() {
        let titles: () -> [String] = { [FL("上边距"), FL("左边距"), FL("下边距", context: "slider"), FL("右边距")] }
        #expect(inLanguage(.zhHans, titles) == ["上边距", "左边距", "下边距", "右边距"], "Simplified Chinese is the source text")
        #expect(inLanguage(.fr, titles) == ["Marge supérieure", "Marge gauche", "Marge inférieure", "Marge droite"])
        #expect(inLanguage(.en, titles) == ["Top margin", "Left margin", "Bottom margin", "Right margin"])
        for language in [FlayerL10n.Language.en, .es, .fr, .de, .ptBR, .ru] {
            for title in inLanguage(language, titles) {
                #expect(title.unicodeScalars.allSatisfy { !(0x4E00...0x9FFF).contains($0.value) }, "\(language.rawValue): \(title) is translated")
            }
        }
    }

    @Test func theRowsOfOneColumnShareTheWidestLabelAndALongPlaceholderMakesTheRunLeading() {
        let zh = inLanguage(.zhHans) { (FL("首选字幕语言"), FL("首选音轨语言"), FL("ja, jpn（留空保持文件默认）")) }
        let zhColumn: [(label: String, prompt: String?)] = [(zh.0, "zh, chi, en"), (zh.1, zh.2)]
        let zhWidths = [zh.0, zh.1].map { SettingsFieldRow.labelColumnWidth(label: $0, column: zhColumn) }
        #expect(zhWidths[0] == zhWidths[1], "equally wide Chinese labels: one column")
        #expect(!SettingsFieldRow.runTextIsLeading(prompts: ["zh, chi, en", zh.2]), "Chinese keeps its right-aligned text")

        let fr = inLanguage(.fr) { (FL("首选字幕语言"), FL("首选音轨语言"), FL("ja, jpn（留空保持文件默认）")) }
        let frColumn: [(label: String, prompt: String?)] = [(fr.0, "zh, chi, en"), (fr.1, fr.2)]
        let a = SettingsFieldRow.labelColumnWidth(label: fr.0, column: frColumn), b = SettingsFieldRow.labelColumnWidth(label: fr.1, column: frColumn)
        #expect(a == b, "both rows of the run take the widest label as their label column")
        #expect(a >= FlayerFit.textWidth(fr.0, font: .systemFont(ofSize: NSFont.systemFontSize)))
        #expect(a >= FlayerFit.textWidth(fr.1, font: .systemFont(ofSize: NSFont.systemFontSize)))
        #expect(SettingsFieldRow.runTextIsLeading(prompts: ["zh, chi, en", fr.2]), "a long placeholder is a hint: leading text")
        #expect(SettingsFieldRow.labelColumnWidth(label: "x", column: []) == FlayerFit.textWidth("x", font: .systemFont(ofSize: NSFont.systemFontSize)), "a row on its own is unchanged")
    }

    @Test func anEmptyMultiLineFieldBesideItsLabelIsOutlinedLikeAnEmptyFieldWithoutPlaceholder() {
        #expect(SettingsFieldRow.isOutlinedSideBySide(prompt: nil, multiline: false))
        // Round 2c (item B): the outline for an empty multi-line field beside its label is limited to the eight languages that changed
        // in round 2b; Simplified and Traditional Chinese are drawn as designed (the old expectation was true for every language).
        #expect(SettingsFieldRow.isOutlinedSideBySide(prompt: "逗号或换行分隔", multiline: true, language: .ko), "its placeholder reads as a hint, not as a field")
        #expect(!SettingsFieldRow.isOutlinedSideBySide(prompt: "逗号或换行分隔", multiline: true, language: .zhHans))
        #expect(!SettingsFieldRow.isOutlinedSideBySide(prompt: "逗号或换行分隔", multiline: true, language: .zhHant))
        #expect(!SettingsFieldRow.isOutlinedSideBySide(prompt: "https://your-host/translate", multiline: false), "a single-line field with a placeholder is unchanged")
    }

    // MARK: Round 3: capture location rows (S-M1) and playback pop-up row inside a grouped Form (S-S3)

    @Test func captureLocationRowsKeepTheButtonsWholeAndSqueezeThePathInEveryLanguage() {
        let shortPaths = ["~/Pictures/Flayer", "~/Movies/Flayer", "~/Music/Flayer"]
        let longPath = "~/Movies/Archive/2026/ProjectRecordings/Subfolder/AudioCaptureOutput"
        for language in FlayerL10n.Language.allCases {
            inLanguage(language) {
                let width = max(860 - FlayerSettingsSidebarMetrics.current.ideal, 520)
                let heights = (shortPaths + [longPath]).map { path in
                    settled(Form { Section { CaptureLocationRow(path: path, choose: {}, open: {}) } }.formStyle(.grouped), width: width).fittingSize.height
                }
                for height in heights {
                    #expect(abs(height - heights[0]) <= 1, "\(language.rawValue): capture location rows must stay one line (\(heights))")
                }
                let narrow = settled(Form { Section { CaptureLocationRow(path: longPath, choose: {}, open: {}) } }.formStyle(.grouped), width: 520).fittingSize
                #expect(narrow.width <= 520.5 && abs(narrow.height - heights[0]) <= 1, "\(language.rawValue) narrow capture row: \(narrow)")
            }
        }
    }

    @Test func thePlaybackSimilarFilesRowStacksInsideAGroupedFormInLongLanguagesAndStaysInlineInChinese() {
        @MainActor func sectionHeight(_ language: FlayerL10n.Language, width: CGFloat? = nil) -> CGFloat {
            inLanguage(language) {
                let paneWidth = width ?? (860 - FlayerSettingsSidebarMetrics.current.ideal)
                var value = SimilarFilesPolicy.similar
                let view = Form {
                    Section {
                        FlayerArrangementGroup {
                            PlaybackSettingsPane.similarFilesRow(selection: Binding(get: { value }, set: { value = $0 }))
                        }
                    }
                }.formStyle(.grouped)
                return settled(view, width: paneWidth).fittingSize.height
            }
        }
        let zhDefault = sectionHeight(.zhHans)
        let zhNarrow = sectionHeight(.zhHans, width: 520)
        #expect(abs(zhDefault - zhNarrow) <= 1, "Simplified Chinese stays inline even at the narrowest pane")
        for language in [FlayerL10n.Language.de, .fr, .ru, .ptBR] {
            let height = sectionHeight(language)
            #expect(height > zhDefault + 14, "\(language.rawValue) stacks in the grouped form so the pop-up value is whole (\(height) against \(zhDefault))")
        }
    }

    // MARK: Round 3b: S1 (.infinity probe + narrow 3-button capture row), S2 (12-pt shared picker gutter), S4 (Korean SettingsNote)

    private struct InfinityWidthProbeLayout: Layout {
        let onMeasured: @Sendable (CGSize, CGSize) -> Void

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            guard let subview = subviews.first else { return .zero }
            let inf = subview.sizeThatFits(ProposedViewSize(width: .infinity, height: nil))
            let unspec = subview.sizeThatFits(.unspecified)
            onMeasured(inf, unspec)
            return subview.sizeThatFits(proposal)
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
        }
    }

    @Test func captureRowLayoutReturnsAFiniteCappedSizeForInfinityAndKeepsAllThreeButtonsWholeInANarrowRow() {
        let longPath = "~/Movies/Archive/2026/ProjectRecordings/Subfolder/AudioCaptureOutput"

        // 1. Direct .infinity probe on CaptureLocationTrailingLayout (capped and uncapped) and on CaptureLocationRow.
        for language in [FlayerL10n.Language.zhHans, .de, .fr, .es, .ru] {
            inLanguage(language) {
                final class Box: @unchecked Sendable { var inf: CGSize = .zero; var unspec: CGSize = .zero }
                let cappedBox = Box(), uncappedBox = Box(), rowBox = Box()
                let rowCap: CGFloat = 390
                _ = settled(InfinityWidthProbeLayout(onMeasured: { cappedBox.inf = $0; cappedBox.unspec = $1 }) {
                    CaptureLocationTrailingLayout(spacing: FlayerSpace.sm, idealCap: 260, availableRowWidth: rowCap) {
                        Text(verbatim: longPath).lineLimit(1).truncationMode(.middle)
                        SettingsButton(FL("选择…")) {}
                        SettingsButton(FL("打开")) {}
                        SettingsButton(FL("恢复默认")) {}
                    }
                }, width: rowCap)
                #expect(cappedBox.inf.width.isFinite && cappedBox.inf.width > 0, "\(language.rawValue) capped .infinity: \(cappedBox.inf)")
                #expect(cappedBox.inf.width <= rowCap + 0.5, "\(language.rawValue) capped .infinity must stay <= \(rowCap): \(cappedBox.inf)")

                _ = settled(InfinityWidthProbeLayout(onMeasured: { uncappedBox.inf = $0; uncappedBox.unspec = $1 }) {
                    CaptureLocationTrailingLayout(spacing: FlayerSpace.sm) {
                        Text(verbatim: longPath).lineLimit(1).truncationMode(.middle)
                        SettingsButton(FL("选择…")) {}
                        SettingsButton(FL("打开")) {}
                        SettingsButton(FL("恢复默认")) {}
                    }
                }, width: 520)
                #expect(uncappedBox.inf.width.isFinite && abs(uncappedBox.inf.width - uncappedBox.unspec.width) <= 0.5,
                        "\(language.rawValue) uncapped .infinity: \(uncappedBox.inf) vs \(uncappedBox.unspec)")

                _ = settled(InfinityWidthProbeLayout(onMeasured: { rowBox.inf = $0; rowBox.unspec = $1 }) {
                    CaptureLocationRow(path: longPath, canReset: true, choose: {}, open: {}, reset: {})
                }, width: 520)
                #expect(rowBox.inf.width.isFinite && rowBox.inf.width > 0, "\(language.rawValue) row .infinity: \(rowBox.inf)")
            }
        }

        // 2. Narrow row with a long path and all three buttons including Reset in every language.
        for language in FlayerL10n.Language.allCases {
            inLanguage(language) {
                let minPaneWidth = 720 - FlayerSettingsSidebarMetrics.current.ideal
                for width in [CGFloat(520), minPaneWidth] {
                    let row = Form {
                        Section {
                            CaptureLocationRow(path: longPath, canReset: true, choose: {}, open: {}, reset: {})
                        }
                    }.formStyle(.grouped)
                    let size = settled(row, width: width).fittingSize
                    #expect(size.width <= width + 0.5 && size.height.isFinite && size.height > 20,
                            "\(language.rawValue) narrow 3-button capture row at \(width): \(size)")
                }

                // All three buttons keep their natural widths inside a narrow trailing offer where the path is squeezed.
                let naturalButtons = [FL("选择…"), FL("打开"), FL("恢复默认")].map { title in
                    NSHostingView(rootView: SettingsButton(title) {}.fixedSize()).fittingSize.width
                }
                let expectedButtonsWidth = naturalButtons.reduce(0, +) + FlayerSpace.sm * 2
                let narrowOffer = expectedButtonsWidth + 40
                let trailingHost = settled(
                    CaptureLocationTrailingLayout(spacing: FlayerSpace.sm, idealCap: narrowOffer, availableRowWidth: narrowOffer) {
                        Text(verbatim: longPath).lineLimit(1).truncationMode(.middle)
                        SettingsButton(FL("选择…")) {}
                        SettingsButton(FL("打开")) {}
                        SettingsButton(FL("恢复默认")) {}
                    },
                    width: narrowOffer
                )
                #expect(trailingHost.fittingSize.width >= expectedButtonsWidth - 0.5 && trailingHost.fittingSize.width <= narrowOffer + 0.5,
                        "\(language.rawValue) 3 buttons + squeezed path: \(trailingHost.fittingSize.width) vs buttons \(expectedButtonsWidth)")
            }
        }
    }

    @Test func standardSettingsPickerRowsKeepTheTwelvePointGutterSoChineseDeviceRowStaysInline() {
        #expect(SettingsPickerMetrics.defaultInlineGap == FlayerSpace.md)
        inLanguage(.zhHans) {
            let label = FL("输出设备")
            // Pick a device name whose native menu picker measures ~295-305 pt, so label (~52 pt) + 12 pt + picker (~300 pt) <= 390 pt,
            // whereas the 56-pt Playback allowance (~408 pt) would have forced it to stack.
            let candidate = "External Studio Reference Audio Interface (USB)"
            var selected = "dev"
            let pickerWidth = NSHostingView(rootView: Picker(label, selection: Binding(get: { selected }, set: { selected = $0 })) {
                Text(verbatim: FL("跟随系统")).tag("")
                Text(verbatim: candidate).tag("dev")
            }.labelsHidden().pickerStyle(.menu).fixedSize(horizontal: true, vertical: false)).fittingSize.width
            let labelWidth = ceil(FlayerFit.textWidth(label, font: .systemFont(ofSize: NSFont.systemFontSize)))
            // Available row width right between (label + 12 + picker) and (label + 56 + picker):
            let available = ceil(labelWidth + FlayerSpace.md + pickerWidth) + 14
            #expect(labelWidth + SettingsPickerMetrics.wideValueInlineGap + pickerWidth > available + 20,
                    "test row (\(labelWidth) + \(pickerWidth) in \(available)) must fail under a 56-pt shared gutter")

            let inlineHeight = settled(
                SettingsPickerRow(title: label, selection: Binding(get: { selected }, set: { selected = $0 }), items: [
                    ("", FL("跟随系统")),
                    ("dev", candidate),
                ]),
                width: available
            ).fittingSize.height
            let wideHeight = settled(
                SettingsPickerRow(title: label, selection: Binding(get: { selected }, set: { selected = $0 }), items: [
                    ("", FL("跟随系统")),
                    ("dev", candidate),
                ]),
                width: 600
            ).fittingSize.height
            #expect(inlineHeight < 40 && abs(inlineHeight - wideHeight) <= 1,
                    "Simplified Chinese output-device row must stay inline in \(available) pt (got \(inlineHeight) vs \(wideHeight))")
        }
    }

    private struct IntrinsicSizeProbeLayout: Layout {
        let offeredWidth: CGFloat
        let onSize: @Sendable (CGSize) -> Void

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            guard let subview = subviews.first else { return .zero }
            let size = subview.sizeThatFits(ProposedViewSize(width: offeredWidth, height: nil))
            onSize(size)
            return CGSize(width: offeredWidth, height: size.height)
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            guard let subview = subviews.first else { return }
            let size = subview.sizeThatFits(ProposedViewSize(width: offeredWidth, height: nil))
            onSize(size)
            subview.place(at: bounds.origin, proposal: ProposedViewSize(width: offeredWidth, height: size.height))
        }
    }

    @Test func extensionsSettingsPaneAppliesTheKoreanParticleJoinerThroughSettingsNote() async throws {
        try inLanguage(.ko) {
            let realNote = ExtensionsSettingsPane.whisperAndSpeechNote
            #expect(realNote.contains("Mac에서"))
            let font = FlayerFit.nsFont(.cardCaption)

            // Find the prefix widths around "Mac" vs "Mac에서" from the real translated string in ko.json.
            let macRange = try #require(realNote.range(of: "Mac에서"))
            let withoutMac = String(realNote[..<macRange.lowerBound]).trimmingCharacters(in: .whitespaces)
            let withMac = String(realNote[..<realNote.index(macRange.lowerBound, offsetBy: 3)])
            let withMacParticle = String(realNote[..<macRange.upperBound])
            let wWithoutMac = FlayerFit.textWidth(withoutMac, font: font)
            let wWithMac = FlayerFit.textWidth(withMac, font: font)
            let wWithMacParticle = FlayerFit.textWidth(withMacParticle, font: font)
            #expect(wWithoutMac < wWithMac && wWithMac < wWithMacParticle)

            // Offer a width right between "... 이 Mac" and "... 이 Mac에서": plain Text keeps "Mac" on line 1 (width ≈ wWithMac),
            // whereas SettingsNote wired through FlayerShortText wraps "Mac에서" together onto line 2 (width ≈ wWithoutMac).
            let probeWidth = (wWithMac + wWithMacParticle) / 2
            final class SizeBox: @unchecked Sendable { var value: CGSize = .zero }
            let noteBox = SizeBox(), plainBox = SizeBox()
            _ = settled(IntrinsicSizeProbeLayout(offeredWidth: probeWidth, onSize: { noteBox.value = $0 }) {
                SettingsNote(text: realNote)
            }, width: probeWidth)
            _ = settled(IntrinsicSizeProbeLayout(offeredWidth: probeWidth, onSize: { plainBox.value = $0 }) {
                Text(realNote).settingsCaption().fixedSize(horizontal: false, vertical: true)
            }, width: probeWidth)
            #expect(plainBox.value.width > wWithoutMac + 12, "plain Text leaves 'Mac' at the end of line 1 (\(plainBox.value.width))")
            #expect(noteBox.value.width < plainBox.value.width - 10 && noteBox.value.width <= wWithoutMac + 4,
                    "SettingsNote must wrap 'Mac에서' onto line 2 together (got \(noteBox.value.width) vs plain \(plainBox.value.width))")
        }

        // Also host the real ExtensionsSettingsPane in Korean using an isolated temp folder so ~/Library is untouched.
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-ExtS4-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let coordinator = PlaybackCoordinator(
            configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: tempDir.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: tempDir.appendingPathComponent("library.sqlite"))
        )
        let session = FlayerSession(controller: coordinator)
        let modelsFolder = tempDir.appendingPathComponent("Models", isDirectory: true)
        // The search runs over the temporary folder only: nothing of the real model folders is read or hashed.
        let whisperList = WhisperModelListModel(folder: modelsFolder,
                                                discovery: WhisperModelDiscovery(modelFolder: modelsFolder, roots: [modelsFolder]),
                                                listFiles: { _ in [] })
        inLanguage(.ko) {
            let paneWidth = 860 - FlayerSettingsSidebarMetrics.current.ideal
            let host = settled(ExtensionsSettingsPane(session: session, whisperModels: whisperList).formStyle(.grouped), width: paneWidth)
            #expect(host.fittingSize.width <= paneWidth + 0.5 && host.fittingSize.height > 200)
        }
        await coordinator.shutdown()
        coordinator.library.close()
    }
}
