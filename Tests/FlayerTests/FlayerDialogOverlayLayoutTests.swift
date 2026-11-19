import AppKit
import SwiftUI
import Testing
@testable import Flayer

/// Lane D of the layout stage: dialogs, overlays, utility panels and the NAS / drive browser, laid out for the text of every language
/// (rules G1-G6 and P8-P11 of lab/design/l10n-layout-spec.md).
@MainActor
@Suite("Dialog, overlay and panel layout in every language")
struct FlayerDialogOverlayLayoutTests {
    private let languages = FlayerL10n.Language.allCases

    private func host<V: View>(_ view: V, width: CGFloat) -> NSHostingView<some View> {
        let host = NSHostingView(rootView: view.frame(width: width))
        host.frame = NSRect(x: 0, y: 0, width: width, height: 100)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return host
    }

    // MARK: The form's label column (G1)

    @Test func aLabelFollowedByAControlIsOneRowAndEverythingElseStandsAlone() {
        typealias Row = FlayerFormLayout.Row
        let slots: [FlayerFormSlot] = [.full, .label(minWidth: 10), .control, .label(minWidth: 4), .full, .control, .label(minWidth: 1), .control]
        #expect(FlayerFormLayout.rows(of: slots) == [Row.full(0), .pair(label: 1, control: 2), .full(3), .full(4), .full(5), .pair(label: 6, control: 7)])
    }

    @Test func theLabelColumnKeepsTheChineseWidthGrowsToTheWidestLabelAndNeverCutsAWord() {
        // Short labels: the design's column.
        #expect(FlayerFormLayout.labelColumn(widest: 40, floor: 30, total: 432, minimum: 92, share: 0.4) == 92)
        // A longer label: its width, up to the share of the form.
        #expect(FlayerFormLayout.labelColumn(widest: 140, floor: 60, total: 432, minimum: 92, share: 0.4) == 140)
        #expect(FlayerFormLayout.labelColumn(widest: 300, floor: 60, total: 432, minimum: 92, share: 0.4) == 432 * 0.4)
        // A word wider than the share still wins: no word is cut.
        #expect(FlayerFormLayout.labelColumn(widest: 300, floor: 200, total: 432, minimum: 92, share: 0.4) == 200)
    }

    private func labelHeight(_ label: String, width: CGFloat = 432) -> CGFloat {
        host(FlayerForm { FlayerDialogRow(label: label) { Color.clear.frame(height: 4) } }, width: width).fittingSize.height
    }

    @Test func aDialogLabelStaysOnOneLineWhenTheColumnCanHoldItInEveryLanguage() {
        let keys = ["取帧方式", "张数", "间隔", "最大宽度", "格式", "拼图列数", "保存到", "保存为", "字幕帧率", "视频帧率", "额外平移", "第一句", "第二句",
                    "片头长度", "片尾长度", "时间", "无操作", "执行", "平移", "标题"]
        let reference = labelHeight("Ab")
        for language in languages {
            FlayerL10n.$override.withValue(language) {
                let font = FlayerFit.nsFont(.callout)
                for key in keys {
                    let label = FlayerL10n.display(key)
                    let widest = FlayerFit.textWidth(label, font: font)
                    if widest <= 432 * 0.4 {
                        #expect(labelHeight(label) == reference, "\(language.rawValue): '\(label)' wraps")
                    }
                    // Whatever the width, no word of it is wider than the column that is given.
                    let height = labelHeight(label)
                    #expect(height <= reference * 3, "\(language.rawValue): '\(label)' takes \(height)")
                }
            }
        }
    }

    @Test func aLongLabelWrapsAtWordBoundariesAndNeverBreaksAWord() {
        // Wider than the share of the form: it takes two lines, and each line is whole words.
        let label = "Colonnes de la planche de contact complète"
        let font = FlayerFit.nsFont(.callout)
        let one = labelHeight("Ab")
        let height = labelHeight(label)
        #expect(height > one && height < one * 4)
        #expect(FlayerFit.widestUnbreakable(in: label, font: font) < 432 * 0.4)
    }

    @Test func theFormIsNeverWiderThanItsContainer() {
        let wide = FlayerForm {
            FlayerDialogRow(label: "Spalten des Kontaktbogens und noch mehr Wörter") { Stepper("4 Spalten", value: .constant(4)); Spacer() }
            FlayerDialogRow(label: "Aufzeichnungsformat") { Text("MP4-Video (H.264 / AAC, neu kodiert, mit sehr langem Namen") }
        }
        #expect(host(wide, width: 432).fittingSize.width <= 432)
    }

    // MARK: Dialogs in every language

    private func dialogSize<V: View>(_ view: V, width: CGFloat = FlayerMetrics.dialogWidth) -> CGSize {
        FlayerDialog.hostingView(width: width, content: view).fittingSize
    }

    /// Round 2 (D3): a dialog is exactly its width, except that one whose segmented bars do not fit in a line at that width is first
    /// widened, never beyond the wide dialog width. Simplified Chinese, the design, never changes.
    @Test func everyDialogIsItsWidthInEveryLanguageOrWidenedToTheWideWidthWhenItsBarsNeedIt() {
        let folder = URL(fileURLWithPath: "/Volumes/Media/Movies/Alpine Trail")
        for language in languages {
            FlayerL10n.$override.withValue(language) {
                let sizes: [(String, CGSize)] = [
                    ("frame export", dialogSize(FlayerFrameExportDialog(duration: 2600, position: 120, folder: folder) { _ in })),
                    ("shutdown", dialogSize(FlayerShutdownTaskDialog(minutes: 30) { _ in })),
                    ("timing", dialogSize(FlayerSubtitleTimingDialog(destination: folder.appendingPathComponent("a.srt")) { _ in })),
                    ("skip", dialogSize(FlayerSkipRangesDialog(initial: PlaybackRangeSettings(), position: 10) { _ in })),
                    ("snapshot", dialogSize(FlayerSnapshotDialog(renderedDisplay: true, fileName: "a.png", folder: folder, includeSubtitles: true) { _ in })),
                ]
                for (name, size) in sizes {
                    if language == .zhHans {
                        #expect(size.width == FlayerMetrics.dialogWidth, "\(language.rawValue) \(name): \(size)")
                    } else {
                        #expect(size.width >= FlayerMetrics.dialogWidth && size.width <= FlayerMetrics.dialogWideWidth, "\(language.rawValue) \(name): \(size)")
                    }
                    #expect(size.height > 100 && size.height < 900, "\(language.rawValue) \(name): \(size)")
                }
            }
        }
    }

    @Test func aSegmentedChoiceOfADialogBecomesAMenuWhenItsTitlesDoNotFit() {
        // The shutdown dialog's titles in Portuguese do not fit one line at the control width: the menu form is used (G3).
        let long = ["Em um Horário Específico", "Após Inatividade", "Cancelar Temporizador"]
        let control = FlayerMetrics.dialogWidth - FlayerSpace.xl * 2
        #expect(!FlayerFit.segmentsFit(titles: long, available: control))
        #expect(FlayerFit.segmentsFit(titles: ["320", "640", "1280", "1920", "3840"], available: control - FlayerMetrics.formLabelColumn - FlayerSpace.md))
    }

    // MARK: Orphan lines (G1)

    @Test func aDescriptionIsSetSmallerOnlyWhenThatRemovesAnOrphanLine() {
        let font = FlayerFit.nsFont(.surfaceBody)
        let text = FlayerL10n.$override.withValue(.zhHant) { FL("多个本地文件按顺序连成一条可整体拖动的时间线；可为每段设置入点和长度。") }
        var sawOrphanFixed = false
        for width in stride(from: CGFloat(180), through: 460, by: 1) {
            let normal = FlayerLineBreaks.measure(text, font: font, width: width)
            let scale = FlayerLineBreaks.scale(for: text, style: .surfaceBody, textScale: 1, width: width)
            if scale < 1 {
                sawOrphanFixed = true
                let smaller = FlayerLineBreaks.measure(text, font: FlayerFit.nsFont(.surfaceBody, scale: scale), width: width)
                #expect(normal.lastLineCharacters <= FlayerLineBreaks.orphanLimit && smaller.lines < normal.lines, "width \(width)")
            } else {
                // Left alone: one line, or no orphan, or the smaller size would not remove a line.
                #expect(normal.lines <= 1 || normal.lastLineCharacters > FlayerLineBreaks.orphanLimit
                        || FlayerLineBreaks.measure(text, font: FlayerFit.nsFont(.surfaceBody, scale: 0.9), width: width).lines >= normal.lines)
            }
        }
        #expect(sawOrphanFixed, "some width must have an orphan that 0.9 removes")
    }

    @Test func aTextThatFitsOnOneLineIsNeverChanged() {
        #expect(FlayerLineBreaks.scale(for: "Short text", style: .surfaceBody, textScale: 1, width: 400) == 1)
        #expect(FlayerLineBreaks.measure("", font: FlayerFit.nsFont(.surfaceBody), width: 300).lines == 0)
    }

    // MARK: Quick search categories (G6, P10)

    @Test func theCategoryColumnHoldsItsWidestCategoryOnOneLineWithinTheRuleOfG6() {
        for language in languages {
            FlayerL10n.$override.withValue(language) {
                let titles = FlayerQuickSearchScope.allCases.map(\.title)
                let width = QuickSearchLayout.scopeWidth(titles: titles)
                #expect(width >= FlayerMetrics.quickSearchScopeWidth && width <= FlayerFit.SidebarMaximum.quickSearchCategories, "\(language.rawValue): \(width)")
                let widest = titles.map { FlayerFit.textWidth($0, font: FlayerFit.nsFont(.rowLabel, emphasized: true)) }.max() ?? 0
                if width < FlayerFit.SidebarMaximum.quickSearchCategories {
                    #expect(width - FlayerSidebarSizing.chrome(outerPadding: FlayerSpace.sm) >= widest, "\(language.rawValue): the widest category is cut")
                }
            }
        }
        // Simplified Chinese keeps today's width.
        FlayerL10n.$override.withValue(.zhHans) {
            #expect(QuickSearchLayout.scopeWidth(titles: FlayerQuickSearchScope.allCases.map(\.title)) == FlayerMetrics.quickSearchScopeWidth)
        }
    }

    @Test func aWiderCategoryColumnTakesItsWidthFromThePanesAndNeverFromTheResults() {
        let wide = QuickSearchLayout.make(availableWidth: 1000, availableHeight: 600, scopeWidth: 200, wantsScope: true, wantsPreview: true)
        let narrow = QuickSearchLayout.make(availableWidth: 1000, availableHeight: 600, wantsScope: true, wantsPreview: true)
        #expect(wide.mainMinWidth == narrow.mainMinWidth)
        // At 200 the preview goes earlier than at 156, never the results column.
        let tight = QuickSearchLayout.make(availableWidth: QuickSearchLayout.mainPreferredMinWidth + 201 + 225 - 1, availableHeight: 600, scopeWidth: 200,
                                           wantsScope: true, wantsPreview: true)
        #expect(tight.showsScope && !tight.showsPreview)
    }

    @Test func aWrapRowTakesASecondLineInsteadOfBeingCutInTheMiddle() {
        let title = "Wiedergabe läuft gerade jetzt"
        let row = FlayerWrapRow(title: title, symbol: "play.fill", isSelected: true) {}
        let narrow = host(row, width: 140).fittingSize
        let wide = host(row, width: 400).fittingSize
        #expect(wide.height == FlayerMetrics.rowHeight)
        #expect(narrow.height > FlayerMetrics.rowHeight, "wraps onto a second line")
        #expect(narrow.width <= 140)
    }

    // MARK: Sidebar of the drive browser (G6)

    @Test func theDriveBrowserSidebarHoldsItsAddRowsInEveryLanguage() {
        for language in languages {
            FlayerL10n.$override.withValue(language) {
                let titles = [FL("添加共享…"), FL("添加 WebDAV…"), FL("添加服务器…")]
                let note = FL("没有已挂载的网络卷")
                let width = NASBrowserView.sidebarWidth(titles: titles, note: note, textScale: 1)
                #expect(width >= FlayerMetrics.driveSidebarWidth && width <= FlayerFit.SidebarMaximum.drives, "\(language.rawValue): \(width)")
                // The empty-group note is one line wherever the rule's maximum allows it.
                let noteNeeds = FlayerFit.textWidth(note, font: FlayerFit.nsFont(.cardCaption)) + FlayerSpace.sm * 2 + FlayerSpace.control * 2
                if noteNeeds <= FlayerFit.SidebarMaximum.drives - 2 { #expect(width >= noteNeeds, "\(language.rawValue): the note wraps") }
                let widest = titles.map { FlayerFit.textWidth($0, font: FlayerFit.nsFont(.rowLabel, emphasized: true)) }.max() ?? 0
                if width < FlayerFit.SidebarMaximum.drives {
                    #expect(width - FlayerSidebarSizing.chrome(outerPadding: FlayerSpace.sm) >= widest, "\(language.rawValue): an add row is cut")
                }
            }
        }
    }

    @Test func theAddFormsColumnHoldsItsPlaceholdersOrIsAsWideAsTheRuleAllows() {
        for language in languages {
            FlayerL10n.$override.withValue(language) {
                let placeholders = [FL("服务器地址，例如 https://dav.example.com/dav"), FL("用户名（匿名服务器留空）"), FL("服务器地址，例如 http://nas.local:8096"),
                                    FL("共享地址，例如 smb://nas.local/影片"), FL("WebDAV 用户名")]
                let sidebar = NASBrowserView.sidebarWidth(titles: [FL("添加共享…"), FL("添加 WebDAV…"), FL("添加服务器…")], note: FL("没有已挂载的网络卷"), textScale: 1)
                let column = NASBrowserView.formColumnWidth(placeholders: placeholders, sidebarWidth: sidebar, textScale: 1)
                #expect(column >= FlayerMetrics.driveFormColumnWidth && column <= NASBrowserView.formColumnMaximum, "\(language.rawValue): \(column)")
                #expect(column <= FlayerMetrics.driveBrowserWidth - sidebar - 1 - FlayerSpace.xl * 2, "\(language.rawValue): the column fits the pane")
                let widest = placeholders.map { FlayerFit.textWidth($0, font: FlayerFit.nsFont(.body)) }.max() ?? 0
                if column < NASBrowserView.formColumnMaximum { #expect(column - NASBrowserView.fieldChrome >= widest, "\(language.rawValue): a placeholder is cut") }
            }
        }
        FlayerL10n.$override.withValue(.zhHans) {
            #expect(NASBrowserView.formColumnWidth(placeholders: [FL("服务器地址，例如 https://dav.example.com/dav")], sidebarWidth: 220, textScale: 1)
                    == FlayerMetrics.driveFormColumnWidth)
        }
    }

    // MARK: Properties (P6, G1)

    @Test func thePropertiesLabelsNeverBreakInsideAWord() {
        let rows = [(label: "Emplacement", value: "/Volumes/Media/Movies/Alpine Trail/Season 1"), (label: "Durée", value: "44:10"),
                    (label: "Длительность", value: "44:10")]
        let oneLine = host(FilePropertiesView.grid(rows: [(label: "Ab", value: "44:10")], textScale: 1), width: 472).fittingSize.height
        let grid = host(FilePropertiesView.grid(rows: [rows[1], rows[2]], textScale: 1), width: 472).fittingSize.height
        #expect(grid == oneLine * 2 + FlayerSpace.gap, "labels of one word stay on one line")
        // A label of one long word: the column grows to hold it rather than breaking it.
        let long = host(FilePropertiesView.grid(rows: [(label: "Emplacement", value: "44:10")], textScale: 1), width: 472).fittingSize.height
        #expect(long == oneLine)
    }

    // MARK: Translate overlay (P9)

    @Test func theSkippedNoteLosesItsLeadingDotWhenItMovesUnderTheCount() {
        #expect(JobView.withoutLeadingDot("· 3 Effektzeilen übersprungen") == "3 Effektzeilen übersprungen")
        #expect(JobView.withoutLeadingDot("3 plain") == "3 plain")
        #expect(JobView.withoutLeadingDot("") == "")
    }

    // MARK: Utility panels (P11)

    @Test func aPanelOpensTallEnoughForItsContentButNeverShorterThanDesigned() {
        let designed = NSSize(width: 560, height: 520)
        #expect(FlayerUtilityWindows.openingSize(designed: designed, contentHeight: 400, screenHeight: 900) == designed)
        #expect(FlayerUtilityWindows.openingSize(designed: designed, contentHeight: nil, screenHeight: 900) == designed)
        #expect(FlayerUtilityWindows.openingSize(designed: designed, contentHeight: 610, screenHeight: 900) == NSSize(width: 560, height: 610))
        // A tall screen is the limit, a short screen never shrinks the designed size.
        #expect(FlayerUtilityWindows.openingSize(designed: designed, contentHeight: 2000, screenHeight: 800).height == 800)
        #expect(FlayerUtilityWindows.openingSize(designed: designed, contentHeight: 2000, screenHeight: 300).height == 520)
    }

    @Test func aPanelFieldLabelHasItsOwnWidthInEveryLanguageAndTheChineseColumnIsUnchanged() {
        FlayerL10n.$override.withValue(.zhHans) {
            #expect(PanelFieldRow.column(for: ["API Key", FL("语言代码")], textScale: 1) == FlayerMetrics.utilityLabelColumn)
            #expect(PanelFieldRow.column(for: ["AppId", "AppSecret", FL("作品名"), FL("集数")], textScale: 1) == FlayerMetrics.utilityLabelColumn)
        }
        for language in languages {
            FlayerL10n.$override.withValue(language) {
                let labels = ["API Key", FL("语言代码")]
                let column = PanelFieldRow.column(for: labels, textScale: 1)
                let widest = labels.map { FlayerFit.textWidth($0, font: FlayerFit.nsFont(.body)) }.max() ?? 0
                #expect(column >= FlayerMetrics.utilityLabelColumn && column <= 190, "\(language.rawValue): \(column)")
                if widest + 2 <= 190 { #expect(column >= widest, "\(language.rawValue): '\(labels)' wraps beside its field") }
            }
        }
    }

    @Test func theApiKeyPlaceholderFitsItsFieldInEveryLanguage() {
        // The field of the online subtitles panel (620 wide) is about 365 pt: the placeholder of every language is inside it (G5, G7).
        for language in languages {
            FlayerL10n.$override.withValue(language) {
                let width = FlayerFit.textWidth(FL("在 opensubtitles.com 免费申请后粘贴"), font: FlayerFit.nsFont(.body))
                #expect(width <= 360, "\(language.rawValue): \(width)")
            }
        }
    }

    @Test func aPanelWithALongStatusNeedsMoreHeightThanOneWithout() {
        func page(_ status: String?) -> some View {
            UtilityPanelPage(title: "KI-Transkription", status: status) { Section("Erkennungs-Engine") { Text("Engine"); Text("Modell") } }
        }
        let plain = FlayerUtilityWindows.fittingHeight(of: page(nil), width: 560)
        let withStatus = FlayerUtilityWindows.fittingHeight(of: page("Kein verwendbares whisper.cpp-Programm oder -Modell gefunden. Modelldatei prüfen und noch viel mehr Text, damit er umbrechen muss."), width: 560)
        #expect(plain != nil && withStatus != nil)
        #expect((withStatus ?? 0) > (plain ?? 0))
    }
}
