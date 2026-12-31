import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Flayer

private struct SettingsRowWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// The settings notes that moved behind an info button.
@Suite("Settings help button")
@MainActor
struct SettingsHelpTests {
    @Test func theButtonExposesTheUnchangedTextAsTooltipAndHint() {
        let button = SettingsHelpButton([SettingsHelpText.interfaceLanguage])
        #expect(button.tooltip == SettingsHelpText.interfaceLanguage)
        #expect(button.accessibilityHint == SettingsHelpText.interfaceLanguage)
        let two = SettingsHelpButton([SettingsHelpText.qualityPresetScaling, SettingsHelpText.qualityPresetCeiling])
        #expect(two.tooltip == SettingsHelpText.qualityPresetScaling + "\n\n" + SettingsHelpText.qualityPresetCeiling)
        #expect(SettingsHelp.buttonSize == 17 && SettingsHelp.popoverMaxWidth == 320)
    }

    @Test func aMovedNoteStillFindsItsPaneInTheSidebarSearch() {
        // "hermite" and "fruit" are only in the moved quality-preset note, not in the pane's keywords.
        #expect(!FlayerSettingsPane.engine.keywords.lowercased().contains("hermite"))
        #expect(FlayerSettingsPane.matching("hermite").contains(.engine))
        #expect(FlayerSettingsPage.matching("hermite").contains(.pane(.engine)))
        #expect(FlayerSettingsPane.matching("System Events").isEmpty, "a note that stays visible is not indexed")
        #expect(FlayerSettingsPage.matching("System Events").isEmpty, "a note that stays visible is not indexed")
        for pane in FlayerSettingsPane.allCases {
            for text in SettingsHelpText.texts(for: pane) {
                let word = String(text.prefix(6))
                #expect(FlayerSettingsPane.matching(word).contains(pane), "\(pane): \(word)")
                #expect(FlayerSettingsPage.matching(word).contains(.pane(pane)), "sidebar page matcher \(pane): \(word)")
            }
        }
    }

    /// Behavioural count: the notes that remain visible per pane source file are fewer than before the move (50 call sites).
    @Test func theVisibleNoteCountWentDownByTheMovedNotes() throws {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Flayer/Flayer/Settings")
        var total = 0
        for file in try FileManager.default.contentsOfDirectory(atPath: dir.path) where file.hasSuffix(".swift") {
            let text = try String(contentsOf: dir.appendingPathComponent(file), encoding: .utf8)
            total += text.components(separatedBy: "SettingsNote(text:").count - 1
        }
        #expect(total == 58, "50 call sites before; 11 moved behind an info button (压缩音频直通 and HTTP 代理 stay visible again: a consequence warning and traffic routing); the audio pane then gained six visible notes by design (audio-ui-design 2.2-2.7: smart mode, surround, system spatial, remembered devices, its empty state, audio processing); the keyboard pane then gained one visible note by design (what the 长按 → / ← switch does); the general/privacy TMDB key block then gained one visible note by design (TMDB key settings: Keychain storage and built-in key fallback when the key field is open); the accounts pane then lost one by design (browser sign-in redesign: the line that repeated the browser list notice is replaced by result rows under the 读取 row); the network video cache section then gained one visible note by design (spec 5.2: inline SettingsNote 网络视频缓存已清除 shown after clearing the cache); the general/privacy online-posters block split its paragraph into two short notes by design (T24 consent:S2: title search vs TMDB detail-page requests and 7-day cache); the library pane then gained one visible note by design (films-061: clearing play history keeps manual placements while 清除手动归类 deletes all of them); the 影视 pane (VodSettingsPane, three notes) then moved into the Settings directory by design (070 foundation, app-shell file ownership), and the general pane gained one visible note by design (the subtitle note of 14.1); the keyboard pane then gained one by design (070 spec-keys 2: the hint under the hide-key controls) and the subtitles pane one (070 spec-local-tools 2: what the OpenSubtitles sign-in token is kept for and that it expires); the 影视 pane then gained eight by design (070 spec-vod-settings: the page is one section per group of features, and what a feature connects to, what a rule covers and what is kept only until the app quits stay visible); five notes that explain one control then moved under that control's title (0.8.0 S10: the default engine, hardware decoding, the hold-arrow switch, the headphone-surround switch and system spatial audio), while group notes stayed as section footers")
    }

    /// The notes about what leaves the machine, what stops working and how traffic is routed stay in the pane, and none of the
    /// moved texts is one of them.
    @Test func privacyWarningAndRoutingNotesStayVisible() throws {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Flayer/Flayer/Settings")
        var source = ""
        for file in try FileManager.default.contentsOfDirectory(atPath: dir.path) where file.hasSuffix(".swift") && file != "SettingsHelp.swift" {
            source += try String(contentsOf: dir.appendingPathComponent(file), encoding: .utf8)
        }
        let visible = ["关闭后不再写入新的历史记录和播放位置", "直播和网页解析按平台自动设置请求头", "直通时无法使用音效、均衡器", "用于网络媒体连接", "每个平台使用独立的网页数据"]
        for text in visible { #expect(source.contains("SettingsNote(text: FL(\"" + text), "\(text)") }
        let moved = FlayerSettingsPane.allCases.flatMap { SettingsHelpText.texts(for: $0) }
        #expect(moved.count == 15, "13 before 0.7.0; the keyboard pane gained the two texts of the hide key (070 spec-keys 2)")
        for text in moved {
            for word in ["钥匙串", "Cookie", "清除", "删除", "代理", "无法使用"] { #expect(!text.contains(word), "\(word) in a moved note: \(text)") }
        }
    }

    /// S-S4 / S3: the two remarks of 允许系统空间音频 sit behind the info button, the sidebar's page matcher finds them, and the
    /// visible caption stays within 3 lines down to the minimum 720-pt Settings window in every language.
    @Test func theSystemSpatialRemarksLiveInTheAudioInfoPopoverAndItsCaptionFitsThreeLines() {
        let audioTexts = SettingsHelpText.texts(for: .audio)
        #expect(audioTexts.contains(SettingsHelpText.systemSpatialControlCenter))
        #expect(audioTexts.contains(SettingsHelpText.systemSpatialEngine))
        #expect(FlayerSettingsPane.matching("控制中心").contains(.audio))
        #expect(FlayerSettingsPage.matching("控制中心").contains(.pane(.audio)))
        FlayerL10n.$override.withValue(.en) {
            #expect(FlayerSettingsPane.matching("Control Center").contains(.audio))
            #expect(FlayerSettingsPage.matching("Control Center").contains(.pane(.audio)))
        }
        FlayerL10n.$override.withValue(.de) {
            #expect(FlayerSettingsPane.matching("Kontrollzentrum").contains(.audio))
            #expect(FlayerSettingsPage.matching("Kontrollzentrum").contains(.pane(.audio)))
        }
        FlayerL10n.$override.withValue(.ru) {
            #expect(FlayerSettingsPage.matching("Пункте управления").contains(.pane(.audio)))
        }

        let font = FlayerFit.nsFont(.roomNote)
        /// The real horizontal text width of a row on the page: its form (as `FlayerSettingsDetail` builds it) at the
        /// pane width, with an empty probe row in the same Section as the note whose width is read from its geometry.
        func realRowWidth(paneWidth: CGFloat) -> CGFloat {
            var measured: CGFloat = 0
            let host = NSHostingView(rootView: AnyView(
                Form {
                    Section {
                        Toggle("x", isOn: .constant(true))
                        Color.clear.frame(height: 12)
                            .background(GeometryReader { proxy in Color.clear.preference(key: SettingsRowWidthKey.self, value: proxy.size.width) })
                    }
                }
                .settingsPageForm(width: paneWidth)
                .onPreferenceChange(SettingsRowWidthKey.self) { measured = $0 }
                .frame(width: paneWidth, height: 300, alignment: .topLeading)
            ))
            host.frame = NSRect(x: 0, y: 0, width: paneWidth, height: 300)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            for _ in 0..<8 {
                host.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            window.close()
            return measured
        }

        for language in FlayerL10n.Language.allCases {
            FlayerL10n.$override.withValue(language) {
                for paneWidth in SettingsPaneTestWidths.pages {
                    let textWidth = realRowWidth(paneWidth: paneWidth)
                    #expect(textWidth > 0 && textWidth <= paneWidth, "\(language.rawValue): probe row \(textWidth) in pane \(paneWidth)")
                    let caption = FL("打开后，多声道声音交给 macOS，由系统决定是否做空间音频；Flayer 自己的耳机环绕随之关闭。")
                    let shown = FlayerFit.displayText(caption, font: font, width: textWidth, language: language)
                    let lines = FlayerFit.lineCount(shown, font: font, width: textWidth)
                    #expect(lines <= 3, "\(language.rawValue) at \(paneWidth) (real text width \(textWidth) pt): caption takes \(lines) lines")

                    // Also verify the real hosted SettingsNote on the page never exceeds 3 lines.
                    @MainActor func height(_ text: String) -> CGFloat {
                        let host = NSHostingView(rootView: Form { Section { SettingsNote(text: text) } }.settingsPageForm(width: paneWidth)
                            .frame(width: paneWidth, height: 300, alignment: .topLeading))
                        host.frame = NSRect(x: 0, y: 0, width: paneWidth, height: 300)
                        // The rows of a scroll view exist only in a window.
                        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                        window.isReleasedWhenClosed = false
                        window.contentView = host
                        defer { window.contentView = nil; window.close() }
                        for _ in 0..<3 { host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
                        return host.settingsFormHeight
                    }
                    let actual = height(caption), threeLines = height("A\nB\nC")
                    #expect(actual > 0 && actual <= threeLines + 2,
                            "\(language.rawValue) hosted at \(paneWidth): \(actual) vs 3-line \(threeLines)")
                }
            }
        }
    }

    /// The real text width of a row of a grouped Form `paneWidth` wide (an empty probe row in the same Section, read from its geometry).
    private func probedRowWidth(paneWidth: CGFloat) -> CGFloat {
        var measured: CGFloat = 0
        let host = NSHostingView(rootView: AnyView(
            Form {
                Section {
                    Toggle("x", isOn: .constant(true))
                    Color.clear.frame(height: 12)
                        .background(GeometryReader { proxy in Color.clear.preference(key: SettingsRowWidthKey.self, value: proxy.size.width) })
                }
            }
            .formStyle(.grouped)
            .onPreferenceChange(SettingsRowWidthKey.self) { measured = $0 }
            .frame(width: paneWidth, height: 300, alignment: .topLeading)
        ))
        host.frame = NSRect(x: 0, y: 0, width: paneWidth, height: 300)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        for _ in 0..<8 {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        window.close()
        return measured
    }

    /// The model note of the transcription panel (panel-transcription-translate-failed-narrow, the 480-pt minimum width): the Japanese
    /// display text takes exactly as many lines as the plain text.
    @Test func theJapaneseModelNoteOfTheNarrowTranscriptionPanelTakesNoMoreLinesThanItsPlainText() {
        FlayerL10n.$override.withValue(.ja) {
            let font = FlayerFit.nsFont(.cardCaption)
            let note = FL("Apple 语音识别使用系统自带的识别功能，不需要下载模型。")
            #expect(note.contains("システム内蔵"), "the real ja note: \(note)")
            let width = probedRowWidth(paneWidth: FlayerMetrics.utilityTranscriptionMinimum.width)
            #expect(width > 100 && width < FlayerMetrics.utilityTranscriptionMinimum.width, "probe row \(width)")
            let plainLines = FlayerFit.lineCount(note, font: font, width: width)
            let shown = FlayerFit.displayText(note, font: font, width: width, language: .ja)
            #expect(FlayerFit.lineCount(shown, font: font, width: width) == plainLines,
                    "plain \(plainLines) lines, shown \(FlayerFit.lineCount(shown, font: font, width: width)) at \(width) pt")
        }
    }
}
