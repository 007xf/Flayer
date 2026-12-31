import AppKit
import CoreText
import Foundation
import SwiftUI
import Testing
@testable import Flayer

/// Layout round 3 & 3b, group T:
/// - T1 / T-M2: Translate overlay uses actual laid-out chrome bounds, drops the 180-pt floor, and scrolls the whole sheet when
///   fixed header + buttons cannot fit (tested at 1180×720, 900×400 with inspector open, and 320×140 mini window in fr and zh).
/// - T2: T-C14 reverted — all states of `WhisperModelDownloadView` ask for one height while keeping balanced failure warnings.
/// - T3: `FlayerBalancedTextLayout` and `FlayerShortTextLayout` are `Sendable`, choose display variants against the current
///   proposal in sizing and placement without callbacks or main-queue hops, and use plain text for unmeasured widths.
/// - T4 / T-S7: Japanese short texts protect hiragana, katakana and kanji runs by grapheme base (including `ｶﾞｲﾄﾞ`, `𠮷田`,
///   prolonged sound marks and iteration marks), tested on both sides of intended break widths, and reach dialog/toggle titles.
/// - T5 / T-C17: Korean particle rule classifies grapheme bases (`café에서` in NFD) and full-width/CJK closing marks (`｝로`, `」로`),
///   and measures only the protected segment (`Mac에`).
/// - T6 / T-S8: Transport bar preserves Simplified Chinese across all widths/states, never drops latency, and shortens live
///   elapsed text in the real hosted bar only when the full sentence would wrap.
/// - T7 / T-C13b / T-C16: `FlayerStatusNotice` defaults to plain `Text` and balances only when opted in (`balanced: true`).
@MainActor
@Suite("Round 3 & 3b group T: text breaking, translate overlay, transport live text and dialogs", .serialized)
struct FlayerRound3LaneTTests {
    private final class WindowBag {
        var windows: [NSWindow] = []
    }
    private let bag = WindowBag()

    init() {
        _ = NSApplication.shared
    }

    private final class ProbeBox<Value> {
        var value: Value?
    }

    private func requireSendable<T: Sendable>(_: T.Type) {}

    private func settled<V: View>(_ view: V, width: CGFloat, height: CGFloat = 320) -> NSHostingView<AnyView> {
        let host = NSHostingView(rootView: AnyView(view
            .frame(width: width, alignment: .topLeading)
            .flayerTextScaleRoot()
            .flayerHostedRoot()))
        host.frame = NSRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        bag.windows.append(window)
        for _ in 0..<6 {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        host.layoutSubtreeIfNeeded()
        return host
    }

    private func settledStage<V: View>(_ view: V, width: CGFloat, height: CGFloat) -> (NSWindow, NSHostingView<AnyView>) {
        let host = NSHostingView(rootView: AnyView(view
            .frame(width: width, height: height)
            .flayerTextScaleRoot()
            .flayerHostedRoot()))
        host.frame = NSRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: width, height: height),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        bag.windows.append(window)
        for _ in 0..<8 {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        return (window, host)
    }

    private func breakLines(_ text: String, font: NSFont, width: CGFloat) -> [String] {
        let attributed = NSAttributedString(string: text, attributes: [.font: font])
        let typesetter = CTTypesetterCreateWithAttributedString(attributed)
        let raw = attributed.string as NSString
        var start = 0
        var lines: [String] = []
        while start < attributed.length {
            let count = max(CTTypesetterSuggestLineBreak(typesetter, start, Double(width)), 1)
            let piece = raw.substring(with: NSRange(location: start, length: min(count, attributed.length - start)))
                .replacingOccurrences(of: String(FlayerFit.wordJoiner), with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            lines.append(piece)
            start += count
        }
        return lines
    }

    private func bitmap(_ host: NSView) -> NSBitmapImageRep? {
        let bounds = host.bounds
        guard bounds.width > 0, bounds.height > 0,
              let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(bounds.width), pixelsHigh: Int(bounds.height),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = bounds.size
        host.cacheDisplay(in: bounds, to: rep)
        return rep
    }

    private func rowHasLitPixels(_ rep: NSBitmapImageRep, yFromTop y: Int, xRange: ClosedRange<Int>, threshold: CGFloat = 0.05) -> Bool {
        guard y >= 0, y < rep.pixelsHigh else { return false }
        for x in stride(from: max(0, xRange.lowerBound), through: min(rep.pixelsWide - 1, xRange.upperBound), by: 2) {
            if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
               c.redComponent > threshold || c.greenComponent > threshold || c.blueComponent > threshold {
                return true
            }
        }
        return false
    }

    private func findScrollViews(in view: NSView) -> [NSScrollView] {
        var found: [NSScrollView] = []
        if let scroll = view as? NSScrollView { found.append(scroll) }
        for sub in view.subviews { found += findScrollViews(in: sub) }
        return found
    }

    private func makeIsolatedSession() throws -> (PlaybackCoordinator, FlayerSession, URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-LaneT-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let coordinator = PlaybackCoordinator(
            configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"))
        )
        return (coordinator, FlayerSession(controller: coordinator), folder)
    }

    // MARK: - T1 & T-M2: Translate overlay uses actual chrome bounds and scrolls whole sheet in mini window

    @Test func translateSheetWidensInLongLanguagesAndKeepsChineseUnchanged() {
        FlayerL10n.$override.withValue(.zhHans) {
            #expect(TranslateSheetLayout.preferredWidth() == FlayerMetrics.sheetWidth)
        }
        let caption = FlayerFit.nsFont(.cardCaption)
        for language in [FlayerL10n.Language.fr, .de, .ru, .es, .ptBR] {
            FlayerL10n.$override.withValue(language) {
                let width = TranslateSheetLayout.preferredWidth()
                #expect(width == TranslateSheetLayout.wideWidth, "\(language.rawValue): \(width)")
                let inner = width - FlayerSpace.xl * 2
                let footer = FL("译文保留原字幕的时间轴与样式，生成新文件，不会覆盖原字幕。完成后自动加载。")
                let status = FL("没有保存译文，原字幕保持不变。")
                #expect(FlayerFit.titleBreak(footer, font: caption, width: inner).lines <= 2,
                        "\(language.rawValue) footer lines at \(inner)")
                #expect(FlayerFit.titleBreak(status, font: caption, width: inner - FlayerSpace.lg * 2).lines == 1,
                        "\(language.rawValue) status lines at \(inner - FlayerSpace.lg * 2)")
            }
        }
        FlayerL10n.$override.withValue(.fr) {
            #expect(TranslateSheetLayout.preferredWidth(windowWidth: 640) == 640 - FlayerSpace.chromeInset * 2)
            #expect(TranslateSheetLayout.preferredWidth(windowWidth: 320, isMiniMode: true) == 320 - FlayerSpace.sm * 2)
        }
    }

    /// T1 leftover: the band between the top chrome and the transport bar can never be smaller than the capsule height in a
    /// non-mini window, because the player window cannot be made smaller than `minimumWindow` (640 x 400; `FlayerWindowController`
    /// sets `window.minSize` to it outside mini mode and to `minimumMiniWindow` inside it). This pins that assumption: the fallback
    /// of `verticalBounds` (whole window minus 8 pt) is reachable only for a window the app does not allow.
    @Test func translateSheetBandCannotCollapseInANonMiniWindow() async throws {
        #expect(FlayerMetrics.minimumWindow.height >= 400 && FlayerMetrics.minimumWindow.width >= 640)
        let minimum = FlayerMetrics.minimumWindow
        // Scale 1.0 and 1.6 (the largest interface text size); the inspector widens by at most 25% and the transport bar is
        // in the two-row tier at this width. Worst case for the measured path: a transport bar as tall as the whole
        // transport area (96 pt) and a top chrome twice its standard height.
        for scale in [CGFloat(1.0), 1.6] {
            let inspector = FlayerMetrics.inspectorWidth(scale: scale)
            let estimated = TranslateSheetLayout.verticalBounds(windowWidth: minimum.width, windowHeight: minimum.height, hasMedia: true,
                                                                inspectorWidth: inspector)
            let topEstimate = FlayerMetrics.topBarTopInset + FlayerMetrics.topBarPillHeight + FlayerSpace.lg
            #expect(estimated.topLimit == topEstimate, "scale \(scale): estimate fell back to the whole window: \(estimated)")
            #expect(estimated.maxHeight > FlayerMetrics.capsuleHeight * 4, "scale \(scale): band \(estimated.maxHeight)")

            let worst = FlayerChromeBounds(topChromeMaxY: (FlayerMetrics.topBarTopInset + FlayerMetrics.topBarPillHeight) * 2,
                                           transportMinY: minimum.height - RoomMetrics.playerLineTop)
            let measured = TranslateSheetLayout.verticalBounds(windowWidth: minimum.width, windowHeight: minimum.height, hasMedia: true,
                                                               inspectorWidth: inspector, chromeBounds: worst)
            #expect(measured.topLimit == worst.topChromeMaxY! + FlayerSpace.lg, "scale \(scale): worst case fell back: \(measured)")
            #expect(measured.bottomLimit == worst.transportMinY! - FlayerSpace.lg)
            #expect(measured.maxHeight >= FlayerMetrics.capsuleHeight, "scale \(scale): worst-case band \(measured.maxHeight)")
        }
    }

    @Test func translateSheetBandOfTheRealChromeAtTheMinimumWindowWithTheInspectorOpen() async throws {
        let (coordinator, session, folder) = try makeIsolatedSession()
        defer { try? FileManager.default.removeItem(at: folder) }
        session.model.phase = .playing
        session.model.duration = 2650
        session.model.media = FlayerMediaInfo(title: "Alpine Trail", subtitle: nil, sourceURL: folder.appendingPathComponent("clip.mkv"),
                                              engine: .mpv, renderer: "Test")
        let minimum = FlayerMetrics.minimumWindow
        for language in [FlayerL10n.Language.fr, .zhHans] {
            FlayerL10n.$override.withValue(language) {
                session.ui.isMiniMode = false
                session.ui.inspectorVisible = true
                session.ui.overlay = .none
                let top = ProbeBox<CGFloat>(), transport = ProbeBox<CGFloat>()
                _ = settledStage(
                    PlayerChromeView(session: session)
                        .onPreferenceChange(FlayerTopChromeMaxYKey.self) { top.value = $0 }
                        .onPreferenceChange(FlayerTransportMinYKey.self) { transport.value = $0 }
                        .background(Color.black)
                        .environment(\.flayerSnapshot, FlayerSnapshotContext(standInGlass: true)),
                    width: minimum.width, height: minimum.height
                )
                guard let topMaxY = top.value, let transportMinY = transport.value else {
                    Issue.record("\(language.rawValue): chrome edges not measured")
                    return
                }
                let band = (transportMinY - FlayerSpace.lg) - (topMaxY + FlayerSpace.lg)
                #expect(band > FlayerMetrics.capsuleHeight * 4,
                        "\(language.rawValue): band \(band) at the minimum window (top \(topMaxY), transport \(transportMinY))")
            }
        }
        await coordinator.shutdown()
        coordinator.library.close()
    }

    @Test func translateSheetClearsChromeInDefaultAndInspectorTwoRowAndMiniWindows() async throws {
        let (coordinator, session, folder) = try makeIsolatedSession()
        defer { try? FileManager.default.removeItem(at: folder) }
        let mediaURL = folder.appendingPathComponent("clip.mkv")
        session.model.phase = .playing
        session.model.duration = 2650
        session.model.position = 1122
        session.model.media = FlayerMediaInfo(title: "Alpine Trail", subtitle: nil, sourceURL: mediaURL, engine: .mpv, renderer: "Test")
        session.model.tracks = [FlayerTrack(id: .init(kind: .subtitle, raw: "1"), title: "Chinese", language: "zh", codec: "ass")]
        session.model.selectedTracks[.subtitle] = .init(kind: .subtitle, raw: "1")

        for language in [FlayerL10n.Language.fr, .zhHans] {
            FlayerL10n.$override.withValue(language) {
                session.model.translationJobs = [
                    FlayerTranslationJob(sourceName: "Alpine Trail.en.srt", engine: .deepLX, targetLanguage: "zh-Hans",
                                         mode: .translatedOnly, completedSegments: 12, totalSegments: 40,
                                         state: .failed(FlayerError(category: .network, message: FL("翻译网络请求失败，请检查连接。"))))
                ]

                // 1. Default size (1180 × 720, inspector closed) and 2. 900 × 400 with inspector open (two-row transport bar).
                for (width, height, inspectorOpen) in [(CGFloat(1180), CGFloat(720), false), (CGFloat(900), CGFloat(400), true)] {
                    session.ui.isMiniMode = false
                    // In so low a window an open list has the place of the controls; under the sheet neither is seen, so the edges are
                    // measured without it.
                    session.ui.inspectorVisible = false

                    // First measure actual laid-out chrome edges on the stage with overlay closed.
                    session.ui.overlay = .none
                    let (_, chromeOnlyHost) = settledStage(
                        PlayerChromeView(session: session)
                            .background(Color.black)
                            .environment(\.flayerSnapshot, FlayerSnapshotContext(standInGlass: true)),
                        width: width, height: height
                    )
                    guard let chromeRep = bitmap(chromeOnlyHost) else {
                        Issue.record("Failed to capture chrome bitmap for \(language.rawValue) at \(width)×\(height)")
                        continue
                    }
                    // Find actual top-bar bottom edge and transport-bar top edge in the left video column (x = 180...480).
                    let topBarMaxY = (0..<Int(height / 2)).last { rowHasLitPixels(chromeRep, yFromTop: $0, xRange: 180...480) } ?? 56
                    let transportMinY = (Int(height / 2)..<Int(height)).first { rowHasLitPixels(chromeRep, yFromTop: $0, xRange: 180...480) } ?? Int(height - 76)
                    if inspectorOpen {
                        // The title, the line and the row stand over each other.
                        #expect(transportMinY <= Int(height) - 96,
                                "Expected two-row transport bar at 900×400 with inspector open, got transportMinY=\(transportMinY)")
                    }

                    // Now open the failed translate overlay in the full PlayerChromeView and capture laid-out button bounds.
                    session.ui.inspectorVisible = inspectorOpen
                    session.ui.overlay = .translate
                    let buttonsBox = ProbeBox<CGRect>()
                    let (_, fullHost) = settledStage(
                        PlayerChromeView(session: session)
                            .onPreferenceChange(TranslateSheetButtonsFrameKey.self) { buttonsBox.value = $0 }
                            .background(Color.black)
                            .environment(\.flayerSnapshot, FlayerSnapshotContext(standInGlass: true)),
                        width: width, height: height
                    )
                    guard let fullRep = bitmap(fullHost) else {
                        Issue.record("Failed to capture overlay bitmap for \(language.rawValue) at \(width)×\(height)")
                        continue
                    }
                    // Clearance bands between top bar and sheet and between sheet and transport bar stay unlit by the sheet plate.
                    let topClearY = topBarMaxY + Int(FlayerSpace.lg / 2)
                    let bottomClearY = transportMinY - Int(FlayerSpace.lg / 2)
                    #expect(!rowHasLitPixels(fullRep, yFromTop: topClearY, xRange: 200...480, threshold: 0.08),
                            "\(language.rawValue) \(width)×\(height) inspector=\(inspectorOpen): sheet encroached top clearance at y=\(topClearY) (topBarMaxY=\(topBarMaxY))")
                    #expect(!rowHasLitPixels(fullRep, yFromTop: bottomClearY, xRange: 200...480, threshold: 0.08),
                            "\(language.rawValue) \(width)×\(height) inspector=\(inspectorOpen): sheet encroached transport clearance at y=\(bottomClearY) (transportMinY=\(transportMinY))")

                    // Footer buttons are visibly placed inside [topBarMaxY + lg, transportMinY - lg], never overlapping transport.
                    #expect(buttonsBox.value != nil,
                            "\(language.rawValue) \(width)×\(height): missing laid-out footer buttons frame")
                    if let buttonsRect = buttonsBox.value {
                        #expect(buttonsRect.height >= FlayerMetrics.capsuleHeight - 1 && buttonsRect.width > 120,
                                "\(language.rawValue) \(width)×\(height): unexpected buttons frame \(buttonsRect)")
                        #expect(buttonsRect.minY >= CGFloat(topBarMaxY) + FlayerSpace.lg - 2,
                                "\(language.rawValue) \(width)×\(height): buttons \(buttonsRect) crossed top clearance (\(topBarMaxY))")
                        #expect(buttonsRect.maxY <= CGFloat(transportMinY) - FlayerSpace.lg + 2,
                                "\(language.rawValue) \(width)×\(height): buttons \(buttonsRect) crossed transport clearance (\(transportMinY))")
                    }
                }

                // 3. Mini window (320 × 140, minimumMiniWindow): no 180-pt floor pushes controls off screen; whole sheet scrolls to buttons.
                session.ui.inspectorVisible = false
                session.ui.isMiniMode = true
                session.ui.overlay = .translate
                let miniSize = FlayerMetrics.minimumMiniWindow
                let miniBounds = TranslateSheetLayout.verticalBounds(windowWidth: miniSize.width, windowHeight: miniSize.height,
                                                                     hasMedia: true, isMiniMode: true)
                let miniSheetWidth = TranslateSheetLayout.preferredWidth(windowWidth: miniSize.width, isMiniMode: true)
                #expect(miniBounds.maxHeight <= miniSize.height - FlayerSpace.sm * 2)
                #expect(TranslateSheetLayout.scrollMode(bounds: miniBounds, sheetWidth: miniSheetWidth,
                                                        hasActiveJob: true, windowHeight: miniSize.height) == .wholeSheet)

                let miniButtonsBox = ProbeBox<CGRect>()
                let (miniWin, miniHost) = settledStage(
                    PlayerChromeView(session: session)
                        .onPreferenceChange(TranslateSheetButtonsFrameKey.self) { miniButtonsBox.value = $0 }
                        .background(Color.black)
                        .environment(\.flayerSnapshot, FlayerSnapshotContext(standInGlass: true)),
                    width: miniSize.width, height: miniSize.height
                )
                let scrollViews = findScrollViews(in: miniHost)
                #expect(!scrollViews.isEmpty, "\(language.rawValue) mini window: expected whole-sheet NSScrollView")
                if let scrollView = scrollViews.first {
                    let frameInWin = scrollView.convert(scrollView.bounds, to: nil)
                    #expect(frameInWin.minY >= 0 && frameInWin.maxY <= miniSize.height + 0.5,
                            "\(language.rawValue) mini window: scroll view frame \(frameInWin) exceeded 0...\(miniSize.height)")
                    if let docView = scrollView.documentView {
                        #expect(docView.bounds.height > scrollView.contentSize.height,
                                "\(language.rawValue) mini window: whole sheet document must be scrollable")
                        // Scroll to the bottom of the sheet and verify footer buttons sit inside the 140-pt mini window!
                        let bottomY = docView.isFlipped
                            ? max(docView.bounds.height - scrollView.contentSize.height, 0)
                            : 0
                        scrollView.contentView.scroll(to: NSPoint(x: 0, y: bottomY))
                        scrollView.reflectScrolledClipView(scrollView.contentView)
                        for _ in 0..<6 {
                            miniHost.layoutSubtreeIfNeeded()
                            miniWin.displayIfNeeded()
                            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                        }
                        #expect(miniButtonsBox.value != nil,
                                "\(language.rawValue) mini window: footer buttons missing from scroll document")
                        if let buttonsRect = miniButtonsBox.value {
                            #expect(buttonsRect.height >= FlayerMetrics.capsuleHeight - 1 && buttonsRect.width > 100,
                                    "\(language.rawValue) mini window: unexpected buttons frame \(buttonsRect)")
                            #expect(buttonsRect.minY >= 0 && buttonsRect.maxY <= miniSize.height + 1,
                                    "\(language.rawValue) mini window: buttons \(buttonsRect) offscreen in 140-pt mini window")
                        }
                    }
                }
            }
        }
        await coordinator.shutdown()
        coordinator.library.close()
    }

    // MARK: - T2 & T7: Revert T-C14 equal-height contract and scope FlayerStatusNotice balancing to opt-in callers

    private final class NoopWhisperDownloader: WhisperModelDownloading {
        func download(_ entry: WhisperModelEntry, progress: @escaping @Sendable (WhisperDownloadProgress) -> Void) async throws -> URL {
            throw WhisperDownloadError.cancelled
        }
        func cancel() {}
    }

    @Test func whisperDialogKeepsOneHeightAfterConsentWhileOptInStatusNoticeBalancesOnlyTargetedWarnings() {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-lane-t-models", isDirectory: true)
        let requirement = WhisperDownloadRequirement(
            folder: folder, readyModel: nil, choices: WhisperModelCatalog.entries,
            preselected: WhisperModelCatalog.recommended, needsVAD: true, existingVAD: nil
        )
        // T2, revised in 0.3.1: the consent page carries the grouped model list and is the tall page, and the dialog is resized when
        // the page changes (at the consent page's height the progress and failure pages were mostly empty). The pages after the
        // click (downloading, network/space/checksum failures) still ask for one identical height, so a failed run does not
        // resize the dialog.
        for language in FlayerL10n.Language.allCases {
            FlayerL10n.$override.withValue(language) {
                var heights: [CGFloat] = []
                for phase in [WhisperModelDownloadModel.Phase.consent,
                              .downloading,
                              .failed(.network),
                              .failed(.notEnoughSpace(needed: 209_094_035, available: 120_000_000)),
                              .failed(.checksumMismatch)] {
                    let model = WhisperModelDownloadModel(requirement: requirement, downloader: NoopWhisperDownloader(), finish: { _ in })
                    model.showForSnapshot(phase: phase,
                                          progress: WhisperDownloadProgress(receivedBytes: 1, expectedBytes: 2, bytesPerSecond: 1),
                                          current: WhisperModelCatalog.recommended)
                    let hosting = FlayerDialog.hostingView(width: FlayerMetrics.dialogWidth, content: WhisperModelDownloadView(model: model))
                    heights.append(hosting.fittingSize.height)
                }
                let afterConsent = Set(heights.dropFirst())
                #expect(afterConsent.count == 1, "\(language.rawValue): expected equal heights after the consent page, got \(heights)")
                #expect(heights[0] >= (afterConsent.max() ?? 0), "\(language.rawValue): the consent page is shorter than the pages after it: \(heights)")
            }
        }

        // T7 & T-C13b: FlayerStatusNotice defaults to plain Text (matching Settings OpenAI connection message), and balances only when `balanced: true`.
        let spanishSpaceWarning = "Espacio en disco insuficiente: se necesitan 209,1 MB y hay 120 MB disponibles."
        let captionFont = FlayerFit.nsFont(.cardCaption)
        let innerColumn: CGFloat = 378
        #expect(FlayerFit.balancedTitleWidth(spanishSpaceWarning, font: captionFont, available: innerColumn) != nil)

        FlayerL10n.$override.withValue(.es) {
            let noticeWidth = innerColumn + FlayerMetrics.noticePaddingHorizontal * 2 + (FlayerMetrics.errorGlyph - 2) + FlayerSpace.sm
            let defaultHost = settled(
                FlayerStatusNotice(symbol: "exclamationmark.triangle.fill", tint: FlayerPalette.warning, text: spanishSpaceWarning),
                width: noticeWidth
            )
            let balancedHost = settled(
                FlayerStatusNotice(symbol: "exclamationmark.triangle.fill", tint: FlayerPalette.warning, text: spanishSpaceWarning, balanced: true),
                width: noticeWidth
            )
            let plainReferenceHost = settled(
                HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.sm) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.flayerGlyph(FlayerMetrics.errorGlyph - 2, weight: .semibold))
                        .foregroundStyle(FlayerPalette.warning)
                    Text(spanishSpaceWarning).flayerFont(.cardCaption)
                        .foregroundStyle(FlayerPalette.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, FlayerMetrics.noticePaddingVertical)
                .padding(.horizontal, FlayerMetrics.noticePaddingHorizontal)
                .background(RoundedRectangle(cornerRadius: FlayerRadius.notice, style: .continuous).fill(FlayerPalette.quietFill)),
                width: noticeWidth
            )
            // Default FlayerStatusNotice renders pixel-identically to plain Text, whereas balanced: true shifts the break!
            if let defData = bitmap(defaultHost)?.tiffRepresentation,
               let refData = bitmap(plainReferenceHost)?.tiffRepresentation,
               let balData = bitmap(balancedHost)?.tiffRepresentation {
                #expect(defData == refData, "Default FlayerStatusNotice must render identically to plain Text")
                #expect(balData != defData, "Opt-in balanced FlayerStatusNotice must rebalance detached unit")
            } else {
                Issue.record("Failed to capture FlayerStatusNotice bitmaps")
            }
        }
    }

    @Test func portugueseOpenAIEngineNoteNeverEndsWithALoneWord() {
        let font = FlayerFit.nsFont(.cardCaption)
        FlayerL10n.$override.withValue(.ptBR) {
            let note = FL("翻译时，字幕文本会发送到你填写的接口。API Key 保存在钥匙串里，不会写入配置文件或日志。")
            for available in [CGFloat(324), 444] {
                let width = FlayerFit.balancedTitleWidth(note, font: font, available: available) ?? available
                let result = FlayerFit.titleBreak(note, font: font, width: width)
                #expect(!FlayerFit.isLoneLastWord(note, result), "width \(available) -> \(width): \(result)")
            }
        }
    }

    // MARK: - T3: Sendable text layouts choose variant synchronously against current proposal

    @Test func textLayoutsAreSendableUsePlainTextWhenUnmeasuredAndAdaptImmediatelyOnResize() {
        requireSendable(FlayerBalancedTextLayout.self)
        requireSendable(FlayerShortTextLayout.self)

        let font = FlayerFit.nsFont(.cardCaption)
        let sample = "ライブブラウザでプラットフォームを選択"
        // Unmeasured widths (nil, .infinity, <= 0) return plain text with no word joiners.
        #expect(FlayerFit.displayText(sample, font: font, width: nil, language: .ja) == sample)
        #expect(FlayerFit.displayText(sample, font: font, width: .infinity, language: .ja) == sample)
        #expect(FlayerFit.displayText(sample, font: font, width: 0, language: .ja) == sample)
        #expect(FlayerFit.displayText("Mac에서", font: font, width: nil, language: .ko) == "Mac에서")

        // The REAL layouts (`FlayerShortTextLayout`, `FlayerBalancedTextLayout`) are offered widths on both sides of the protected
        // run "プラットフォーム" through `sizeThatFits` with explicit proposals; each width must get the variant that fits it.
        let run = "プラットフォーム"
        let compoundWidth = FlayerFit.textWidth(run, font: font)
        // The joined variant may not add a line (rule 2a), so the wide offer leaves room for the whole protected units.
        let wideWidth = compoundWidth + 90
        let narrowWidth = compoundWidth - 14
        #expect(narrowWidth > FlayerFit.textWidth("プラット", font: font) + 4)
        // Variants the layout is expected to pick for each width: joined for the wide one, plain for the narrow one.
        let wideShown = FlayerFit.displayText(sample, font: font, width: wideWidth, language: .ja)
        let narrowShown = FlayerFit.displayText(sample, font: font, width: narrowWidth, language: .ja)
        #expect(wideShown != sample, "The wide width must use the protected variant")
        #expect(narrowShown == sample, "The narrow width must fall back to plain text because the protected run cannot fit")
        let wideLines = breakLines(wideShown, font: font, width: wideWidth).count
        let narrowLines = breakLines(narrowShown, font: font, width: narrowWidth).count
        #expect(!breakLines(wideShown, font: font, width: wideWidth).contains { $0.hasPrefix("ム") || $0.hasPrefix("フォ") },
                "the protected run is whole at the wide width")

        FlayerL10n.$override.withValue(.ja) {
            func controller<V: View>(_ view: V) -> NSHostingController<AnyView> {
                NSHostingController(rootView: AnyView(view.flayerTextScaleRoot().flayerHostedRoot()))
            }
            func height(_ c: NSHostingController<AnyView>, _ width: CGFloat) -> CGFloat {
                c.sizeThatFits(in: CGSize(width: width, height: 20_000)).height
            }
            let shortController = controller(FlayerShortText(text: sample, style: .cardCaption))
            // One line of this style, from an unspecified proposal (fixedSize proposes nil): plain text, no joiners.
            let plainHost = controller(FlayerShortText(text: sample, style: .cardCaption).fixedSize())
            let plain = plainHost.sizeThatFits(in: CGSize(width: 20_000, height: 20_000))
            let lineHeight = plain.height
            #expect(lineHeight > 4)
            #expect(abs(plain.width - FlayerFit.textWidth(sample, font: font)) < 2,
                    "an unspecified proposal uses plain text: \(plain.width) vs \(FlayerFit.textWidth(sample, font: font))")

            func lines(_ h: CGFloat) -> Int { Int((h / lineHeight).rounded()) }
            // Wide, then narrow, then wide again on the SAME hosted view: no state from the previous width may survive.
            #expect(lines(height(shortController, wideWidth)) == wideLines, "wide first: \(height(shortController, wideWidth)) / \(lineHeight)")
            #expect(lines(height(shortController, narrowWidth)) == narrowLines, "narrow after wide: \(height(shortController, narrowWidth)) / \(lineHeight)")
            #expect(lines(height(shortController, wideWidth)) == wideLines, "wide again")
            // And the other order on a fresh view (narrow, then wide).
            let freshController = controller(FlayerShortText(text: sample, style: .cardCaption))
            #expect(lines(height(freshController, narrowWidth)) == narrowLines, "narrow first")
            #expect(lines(height(freshController, wideWidth)) == wideLines, "wide after narrow")
            // Each width yields a different arrangement, so the test would fail if one variant were used for both.
            #expect(wideShown != narrowShown)

            // The balanced layout: the width it returns never exceeds the offer, and the line count follows the variant for that offer.
            let balancedFont = FlayerFit.nsFont(.cardTitle)
            let balancedRun = FlayerFit.textWidth(run, font: balancedFont)
            let balancedController = controller(FlayerBalancedTitle(text: sample, style: .cardTitle, leading: true))
            let balancedPlain = controller(FlayerBalancedTitle(text: sample, style: .cardTitle, leading: true).fixedSize())
                .sizeThatFits(in: CGSize(width: 20_000, height: 20_000))
            #expect(abs(balancedPlain.width - FlayerFit.textWidth(sample, font: balancedFont)) < 2, "unspecified proposal: plain text")
            let balancedLine = balancedPlain.height
            for offered in [balancedRun + 24, balancedRun - 14, balancedRun + 24] {
                let size = balancedController.sizeThatFits(in: CGSize(width: offered, height: 20_000))
                #expect(size.width <= offered + 0.5, "offered \(offered) got \(size.width)")
                let shown = FlayerFit.displayText(sample, font: balancedFont, width: offered, language: .ja)
                let expected = breakLines(shown, font: balancedFont, width: size.width).count
                #expect(Int((size.height / balancedLine).rounded()) == expected,
                        "balanced offered \(offered): height \(size.height)/\(balancedLine) vs \(expected) lines of \(shown)")
            }
        }
    }

    // MARK: - T4 & T-S7: Japanese hiragana/katakana/kanji grapheme-base runs, both sides of break width, dialog & toggle titles

    @Test func japaneseShortTextsProtectHiraganaKatakanaAndKanjiByGraphemeBaseAndReachDialogAndToggleTitles() {
        let cardFont = FlayerFit.nsFont(.cardTitle)
        let captionFont = FlayerFit.nsFont(.cardCaption)
        let bodyFont = FlayerFit.nsFont(.surfaceBody)

        // T4(a) & T4(c): "ファイルまたはフォルダを開く" tested on BOTH sides of the intended break width after "ファイルまたは".
        let cardTitle = "ファイルまたはフォルダを開く"
        let prefixFitsIllegal = FlayerFit.textWidth("ファイルまた", font: cardFont)
        let intendedPrefixWidth = FlayerFit.textWidth("ファイルまたは", font: cardFont)
        let nextCompoundEdge = FlayerFit.textWidth("ファイルまたはフォルダ", font: cardFont)

        // Narrow side: fits "ファイルまた" if unprotected, but does NOT fit "ファイルまたは".
        let belowBreak = (prefixFitsIllegal + intendedPrefixWidth) / 2
        let shownBelow = FlayerFit.displayText(cardTitle, font: cardFont, width: belowBreak, language: .ja)
        let linesBelow = breakLines(shownBelow, font: cardFont, width: belowBreak)
        let plainBelow = breakLines(cardTitle, font: cardFont, width: belowBreak)
        // Rule 2a: the protected variant may not add a line. Here protecting the runs ("ファイル" / "または" / "フォルダを" / "開く")
        // would take four lines against the plain text's three, so the plain text is shown.
        #expect(linesBelow.count <= plainBelow.count, "the shown text never takes more lines than the plain text: \(linesBelow) vs \(plainBelow)")

        // Wide side: fits "ファイルまたは", does NOT fit "ファイルまたはフォルダ".
        let aboveBreak = min(intendedPrefixWidth + 6, nextCompoundEdge - 4)
        let shownAbove = FlayerFit.displayText(cardTitle, font: cardFont, width: aboveBreak, language: .ja)
        let linesAbove = breakLines(shownAbove, font: cardFont, width: aboveBreak)
        #expect(linesAbove == ["ファイルまたは", "フォルダを開く"], "Above intended width (\(aboveBreak)): \(linesAbove)")

        // T4(b) & T4(c): Half-width voiced katakana (ｶﾞｲﾄﾞ), supplementary-plane Han (𠮷田), prolonged sound marks & iteration marks,
        // each tested on both sides of its script-boundary break width!
        let graphemeCases: [(text: String, firstLineAtAbove: String, secondRun: String)] = [
            ("音声のｶﾞｲﾄﾞ表示", "音声の", "ｶﾞｲﾄﾞ"),
            ("担当は𠮷田です", "担当は", "𠮷田です"),
            // Okurigana (kanji + the hiragana that follows it) and a katakana / Latin run before a hiragana are never split.
            ("特製らーめん注文", "特製らーめん", "注文"),
            ("穏やかなｶｰﾌﾞ適用", "穏やかな", "ｶｰﾌﾞ"),
            ("多くの人々が参加", "多くの", "人々が"),
            ("金子みすゞ詩集", "金子みすゞ", "詩集"),
            ("古いイスヾ車体", "古い", "イスヾ"),
        ]
        for item in graphemeCases {
            let wFirst = FlayerFit.textWidth(item.firstLineAtAbove, font: bodyFont)
            let wCombined = FlayerFit.textWidth(item.firstLineAtAbove + item.secondRun, font: bodyFont)
            // Narrow side of the second unit: fits firstLineAtAbove + part of secondRun, but NOT all of it. The protected variant
            // breaks cleanly after firstLineAtAbove; when it would add a line the plain text is shown (rule 2a). Either way no more
            // lines than the plain text, and when the text is protected the second unit stays whole.
            let narrowSide = (wFirst + wCombined) / 2
            let shownNarrow = FlayerFit.displayText(item.text, font: bodyFont, width: narrowSide, language: .ja)
            let narrowLines = breakLines(shownNarrow, font: bodyFont, width: narrowSide)
            #expect(narrowLines.count <= breakLines(item.text, font: bodyFont, width: narrowSide).count, "'\(item.text)' at \(narrowSide): \(narrowLines)")
            if shownNarrow != item.text {
                #expect(narrowLines.first == item.firstLineAtAbove,
                        "'\(item.text)' at narrow side \(narrowSide) split '\(item.secondRun)': \(narrowLines)")
                #expect(narrowLines.contains { $0.hasPrefix(item.secondRun) },
                        "'\(item.secondRun)' must stay intact on next line at \(narrowSide): \(narrowLines)")
            }

            // Wide side: fits firstLineAtAbove + secondRun together on line 1!
            let wideSide = wCombined + 2
            let shownWide = FlayerFit.displayText(item.text, font: bodyFont, width: wideSide, language: .ja)
            let wideLines = breakLines(shownWide, font: bodyFont, width: wideSide)
            #expect(wideLines.first?.hasPrefix(item.firstLineAtAbove + item.secondRun) == true,
                    "'\(item.text)' at wide side \(wideSide) should keep '\(item.firstLineAtAbove + item.secondRun)' together: \(wideLines)")
        }

        // Okurigana (rule 2b): a kanji is never cut from the hiragana that follows it, and a katakana or Latin run is not cut from
        // a following hiragana. Breaks stay allowed after a hiragana run and between a katakana run and a kanji run.
        var protectedAtLeastOnce = 0
        for (text, unit) in [("控えめな設定", "控えめな"), ("ファイルを開く", "開く"), ("名前を入れる", "入れる"), ("設定は控えめです", "控えめです")] {
            let unitStart = text.distance(from: text.startIndex, to: text.range(of: unit)!.lowerBound)
            for width in stride(from: FlayerFit.textWidth(unit, font: bodyFont), through: FlayerFit.textWidth(text, font: bodyFont), by: 1) {
                let shown = FlayerFit.displayText(text, font: bodyFont, width: width, language: .ja)
                guard shown != text else { continue }
                protectedAtLeastOnce += 1
                var offset = 0
                for line in breakLines(shown, font: bodyFont, width: width).dropLast() {
                    offset += line.count
                    #expect(!((unitStart + 1)..<(unitStart + unit.count)).contains(offset),
                            "'\(text)' at \(width) breaks inside '\(unit)': \(breakLines(shown, font: bodyFont, width: width))")
                }
            }
        }
        #expect(protectedAtLeastOnce > 0, "the okurigana rule was exercised")

        // Paragraph of 4+ lines falls back to system breaking; overlong single run falls back rather than overflowing.
        let paragraph = "通常どおりライブ配信サイトを閲覧できます。ライブルームを開いたら、上部の「Flayerでネイティブ再生」をクリックするとFlayerで再生され、最適な画質と回線が自動的に選ばれます。サインイン情報はFlayer内にのみ保存され、システムのブラウザは読み取られません。"
        #expect(FlayerFit.titleBreak(paragraph, font: bodyFont, width: 280).lines >= 4)
        #expect(FlayerFit.displayText(paragraph, font: bodyFont, width: 280, language: .ja) == paragraph)

        let longKatakana = "スーパーカリフラジリスティックエクスピアリドーシャス"
        let narrow = FlayerFit.textWidth("スーパー", font: captionFont)
        #expect(FlayerFit.displayText(longKatakana, font: captionFont, width: narrow, language: .ja) == longKatakana)

        // T4(d): Shared dialog titles (`FlayerDialogFrame`) and toggle titles (`FlayerToggleRow`) route through `FlayerShortText`
        // so Japanese script protection reaches them, while Simplified Chinese and other languages stay untouched.
        // With "あいうえおカキクケさしすせそ" (5 hiragana + 4 katakana + 5 hiragana = 14 full-width chars) at ~8 chars wide:
        // unprotected plain Text easily fits 8 + 6 = 14 chars on 2 lines, whereas Japanese script protection keeps all
        // three runs whole (5 + 4 = 9 > 8, 4 + 5 = 9 > 8) so both `FlayerDialogFrame` and `FlayerToggleRow` wrap onto 3 lines in `.ja`!
        let threeRunTitle = "あいうえおカキクケさしすせそ"
        let sectionFont = FlayerFit.nsFont(.sectionTitle)
        let toggleFont = FlayerFit.nsFont(.body)
        // Rule 2a: protection may not add a line, so the routing is shown with a title whose protected variant keeps the plain line
        // count and moves the break: "あいうえおカキクケ" at ~8 chars is 2 lines either way ("あいうえおカキク" / "ケ" plain,
        // "あいうえお" / "カキクケ" protected), so ja and en have the same height and different pixels.
        let routedTitle = "あいうえおカキクケ"
        let toggleTitle = routedTitle
        let dialogHeaderCol = FlayerFit.textWidth("あいうえおカキク", font: sectionFont) + 4
        let dialogTotalWidth = dialogHeaderCol + FlayerSpace.xl * 2 + FlayerMetrics.actionIconTile + FlayerSpace.md
        // Height and pixels are read while the language override is active (the hosted view lays out under the current language).
        func dialog(_ language: FlayerL10n.Language, _ title: String) -> (height: CGFloat, pixels: Data?) {
            FlayerL10n.$override.withValue(language) {
                let host = settled(FlayerDialogFrame(title: title, onCancel: {}, onConfirm: {}) { EmptyView() }, width: dialogTotalWidth)
                host.appearance = NSAppearance(named: .aqua)
                host.layoutSubtreeIfNeeded()
                let d = bitmap(host)?.representation(using: .png, properties: [:])
                return (host.fittingSize.height, d)
            }
        }
        let jaDialog = dialog(.ja, routedTitle), enDialog = dialog(.en, routedTitle)
        #expect(abs(jaDialog.height - enDialog.height) < 1, "same line count: ja=\(jaDialog.height), en=\(enDialog.height)")
        #expect(jaDialog.pixels != enDialog.pixels, "FlayerDialogFrame title in ja is routed through the script protection")
        let zhDialogHeight = dialog(.zhHans, threeRunTitle).height
        let enDialogHeight = dialog(.en, threeRunTitle).height
        #expect(abs(zhDialogHeight - enDialogHeight) < 1,
                "FlayerDialogFrame title outside ja/ko must stay identical: zh=\(zhDialogHeight), en=\(enDialogHeight)")

        let toggleCol = FlayerFit.textWidth("あいうえおカキク", font: toggleFont) + 4
        let toggleTotalWidth = toggleCol + 68
        func toggle(_ language: FlayerL10n.Language) -> (height: CGFloat, pixels: Data?) {
            FlayerL10n.$override.withValue(language) {
                let host = settled(FlayerToggleRow(title: toggleTitle, isOn: .constant(true)), width: toggleTotalWidth)
                host.appearance = NSAppearance(named: .aqua)
                host.layoutSubtreeIfNeeded()
                let d = bitmap(host)?.representation(using: .png, properties: [:])
                return (host.fittingSize.height, d)
            }
        }
        let jaToggle = toggle(.ja), enToggle = toggle(.en)
        #expect(abs(jaToggle.height - enToggle.height) < 1, "same line count: \(jaToggle.height) / \(enToggle.height)")
        // The system breaks plain Japanese text at the same place here, so only the height (never taller than plain) is pinned for toggles.

        // Strict no-op outside ja / ko for FlayerFit.displayText.
        for lang in FlayerL10n.Language.allCases where lang != .ja && lang != .ko {
            #expect(FlayerFit.displayText(threeRunTitle, font: sectionFont, width: 200, language: lang) == threeRunTitle)
            #expect(FlayerFit.displayText(threeRunTitle, font: toggleFont, width: 200, language: lang) == threeRunTitle)
        }
    }

    // MARK: - T5 & T-C17: Korean particle rule (decomposed Latin, closing marks, protected segment measurement)

    @Test func koreanParticleRuleHandlesDecomposedLatinClosingMarksAndProtectedSegmentWidth() {
        let font = FlayerFit.nsFont(.surfaceBody)
        let joiner = String(FlayerFit.wordJoiner)

        // 1. Decomposed NFD Latin letter ("cafe\u{0301}에서") as well as NFC ("caf\u{00E9}에서").
        let decomposedCafe = "이 cafe\u{0301}에서 재생합니다."
        let shownDecomposed = FlayerFit.displayText(decomposedCafe, font: font, width: 360, language: .ko)
        #expect(shownDecomposed.contains("cafe\u{0301}\(joiner)에서"), "Decomposed Latin accent failed to join: \(shownDecomposed)")

        let precomposedCafe = "이 caf\u{00E9}에서 재생합니다."
        let shownPrecomposed = FlayerFit.displayText(precomposedCafe, font: font, width: 360, language: .ko)
        #expect(shownPrecomposed.contains("caf\u{00E9}\(joiner)에서"))

        // 2. Full-width and CJK closing brackets and quotation marks ("｝로", "」로", "』로", "】으로", "”로").
        for sample in [
            (raw: "변수를 ｛항목｝로 지정합니다.", expected: "｝\(joiner)로"),
            (raw: "메뉴의 「프리셋」로 시작하십시오.", expected: "」\(joiner)로"),
            (raw: "『기본값』로 되돌립니다.", expected: "』\(joiner)로"),
            (raw: "【고화질】으로 전환합니다.", expected: "】\(joiner)으로"),
            (raw: "아래의 “프리셋 불러오기”로 시작하십시오.", expected: "”\(joiner)로"),
        ] {
            let shown = FlayerFit.displayText(sample.raw, font: font, width: 380, language: .ko)
            #expect(shown.contains(sample.expected), "Expected '\(sample.expected)' in '\(shown)'")
        }
        // Opening marks are never joined to what follows.
        let openSample = "“프리셋”과 「항목」을 ｛선택｝"
        let shownOpen = FlayerFit.displayText(openSample, font: font, width: 380, language: .ko)
        #expect(!shownOpen.contains("“\(joiner)") && !shownOpen.contains("「\(joiner)") && !shownOpen.contains("｛\(joiner)"))

        // 3. Measure only the protected segment ("Mac에"), NOT the whole space-delimited word ("Mac에서.").
        let macChars = Array("Mac에서.")
        #expect(FlayerFit.koreanProtectedSegment(macChars, joinBefore: 3) == "Mac에")
        let pathChars = Array("~/Library/Application Support/Flayer/Models에서")
        if let particleIdx = pathChars.firstIndex(of: "에") {
            #expect(FlayerFit.koreanProtectedSegment(pathChars, joinBefore: particleIdx) == "Models에")
        }

        let segmentWidth = FlayerFit.textWidth("Mac에", font: font)
        let wholeWordWidth = FlayerFit.textWidth("Mac에서.", font: font)
        #expect(segmentWidth + 4 < wholeWordWidth)
        let betweenWidth = (segmentWidth + wholeWordWidth) / 2
        // At `betweenWidth`, "Mac에서." does not fit on one line, so the old whole-word check discarded the join and broke "Mac / 에서.".
        // Measuring "Mac에" keeps the join and breaks cleanly as ["Mac에", "서."]!
        let shownBetween = FlayerFit.displayText("Mac에서.", font: font, width: betweenWidth, language: .ko)
        #expect(shownBetween == "Mac\(joiner)에서.")
        #expect(breakLines(shownBetween, font: font, width: betweenWidth) == ["Mac에", "서."])

        // Below "Mac에" width, the join is dropped so "Mac" never overflows.
        let narrowerThanSegment = FlayerFit.textWidth("Mac", font: font) + 1
        #expect(FlayerFit.displayText("Mac에서.", font: font, width: narrowerThanSegment, language: .ko) == "Mac에서.")

        // Hosted Korean shader-chain dialog retains clean accessibility text without U+2060.
        let dialogHost = FlayerL10n.$override.withValue(.ko) {
            FlayerDialog.hostingView(width: FlayerMetrics.dialogWideWidth, content: FlayerShaderChainDialog(
                title: FL("缩放前着色器"), initial: [], levels: [:], presets: [], choices: [], finish: { _ in }
            ))
        }
        #expect(dialogHost.fittingSize.width == FlayerMetrics.dialogWideWidth && dialogHost.fittingSize.height > 100)
    }

    // MARK: - T6 & T-S8: Transport bar preserves Simplified Chinese, never drops latency, and tests real bar choices

    @Test func transportBarPreservesChineseNeverDropsLatencyAndShortensElapsedInRealStage() async throws {
        let (coordinator, session, folder) = try makeIsolatedSession()
        defer { try? FileManager.default.removeItem(at: folder) }
        let mediaURL = folder.appendingPathComponent("live.flv")
        let platform = FlayerLivePlatformInfo(id: "bilibili", displayName: "Bilibili", brandColorHex: 0x00A1D6)
        session.model.phase = .playing
        session.model.media = FlayerMediaInfo(title: "Live Stream", subtitle: nil, sourceURL: mediaURL, engine: .mpv, renderer: "Test")

        func setLive(withElapsed: Bool) {
            session.model.live = FlayerLiveState(
                platform: platform, roomID: "1", roomTitle: "Live", streamer: "Host", viewerCount: 100,
                startedAt: withElapsed ? Date().addingTimeInterval(-3 * 3600 - 9 * 60) : nil,
                variants: [FlayerLiveVariant(id: "orig", label: "Original", height: 1080, framesPerSecond: 60, bitrate: 6_000_000, codec: "hevc")],
                selectedVariantID: "orig", lines: [], selectedLineID: nil, latencySeconds: 2.4,
                reconnectAttempt: 0, isReconnecting: false, danmakuAvailable: false
            )
        }

        func observeTimeline(width: CGFloat, inspectorOpen: Bool, expandedVolume: Bool) -> LiveTimelineView.LaidOutState? {
            session.ui.inspectorVisible = inspectorOpen
            let box = ProbeBox<LiveTimelineView.LaidOutState>()
            _ = settledStage(
                PlayerChromeView(session: session)
                    .onPreferenceChange(LiveTimelineView.LaidOutStateKey.self) { box.value = $0 }
                    .background(Color.black)
                    .environment(\.flayerSnapshot, FlayerSnapshotContext(standInGlass: true)),
                width: width, height: 720
            )
            return box.value
        }

        // 1. Simplified Chinese: full "已开播 …" and "延迟 2.4s" stay intact across inspector closed, inspector open near the
        // single-row breakpoint with expanded volume slider, and when startedAt == nil.
        FlayerL10n.$override.withValue(.zhHans) {
            setLive(withElapsed: true)
            let zhLatency = FlayerL10n.decimal(FL("延迟 %.1fs"), 2.4)
            // Window width 928 with inspector open (348 + 16 = 364) gives transport 928 - 364 - 32 = 532 pt (just above 528 single-row breakpoint!).
            for (winWidth, inspectorOpen, expandedVolume) in [
                (CGFloat(1180), false, false),
                (CGFloat(1180), true, true),
                (CGFloat(928), true, true),
            ] {
                let state = observeTimeline(width: winWidth, inspectorOpen: inspectorOpen, expandedVolume: expandedVolume)
                #expect(state?.visibleElapsed?.hasPrefix("已开播 ") == true,
                        "zhHans at \(winWidth) inspector=\(inspectorOpen) expanded=\(expandedVolume): got \(String(describing: state))")
                #expect(state?.elapsedHelp == nil && state?.elapsedAccessibilityLabel == nil,
                        "zhHans must never switch to shortened duration presentation")
                #expect(state?.visibleLatency == zhLatency,
                        "zhHans at \(winWidth) inspector=\(inspectorOpen) expanded=\(expandedVolume): latency missing")
            }

            // No elapsed time (startedAt == nil) at narrow single-row width with expanded volume: latency is never dropped.
            setLive(withElapsed: false)
            let noElapsedState = observeTimeline(width: 928, inspectorOpen: true, expandedVolume: true)
            #expect(noElapsedState?.visibleLatency == zhLatency,
                    "zhHans without elapsed time must never drop latency: \(String(describing: noElapsedState))")
        }

        // 2. Spanish, German, French, Russian in the real PlayerChromeView with inspector closed vs inspector open:
        //    - Inspector closed (1180 pt): full "on air for …" sentence is shown on one line.
        //    - A row too narrow for the sentence: short duration alone is chosen while
        //      keeping the full sentence in tooltip and VoiceOver label, and keeping latency visible.
        //    - Without elapsed time (`startedAt == nil`): latency is never dropped even in tight bars.
        for language in [FlayerL10n.Language.es, .de, .fr, .ru] {
            FlayerL10n.$override.withValue(language) {
                setLive(withElapsed: true)
                let elapsed = LiveTimelineView.elapsedTexts(seconds: 3 * 3600 + 9 * 60)
                let latency = FlayerL10n.decimal(FL("延迟 %.1fs"), 2.4)

                // Inspector closed at 1180 pt -> full sentence chosen on one line.
                let closedState = observeTimeline(width: 1180, inspectorOpen: false, expandedVolume: false)
                #expect(closedState?.visibleElapsed == elapsed.full,
                        "\(language.rawValue) inspector closed (1180): expected full '\(elapsed.full)', got \(String(describing: closedState))")
                #expect(closedState?.elapsedHelp == nil && closedState?.elapsedAccessibilityLabel == nil)
                #expect(closedState?.visibleLatency == latency)
                #expect((closedState?.height ?? 99) <= FlayerMetrics.transportScrubberHeight + 4)

                // Inspector open at 1180 pt -> single-line transport bar (never wraps onto two lines, latency present).
                let openDefaultState = observeTimeline(width: 1180, inspectorOpen: true, expandedVolume: false)
                #expect(openDefaultState?.visibleElapsed == elapsed.full || openDefaultState?.visibleElapsed == elapsed.short)
                #expect(openDefaultState?.visibleLatency == latency)
                #expect((openDefaultState?.height ?? 99) <= FlayerMetrics.transportScrubberHeight + 4,
                        "\(language.rawValue) inspector open (1180): wrapped to height \(String(describing: openDefaultState?.height))")

                // The row is as wide as the window whatever is open. The first width at which the full sentence no longer fits: the real bar chooses the short duration while preserving full sentence in help & a11y! (Narrower still, the delay gives way as well: play, the state and full screen come first.)
                var tight: CGFloat = 900
                var tightState = observeTimeline(width: tight, inspectorOpen: false, expandedVolume: false)
                while tightState?.visibleElapsed == elapsed.full, tight > 420 {
                    tight -= 20
                    tightState = observeTimeline(width: tight, inspectorOpen: false, expandedVolume: false)
                }
                #expect(tightState?.visibleElapsed == elapsed.short,
                        "\(language.rawValue) \(tight) pt: expected short '\(elapsed.short)', got \(String(describing: tightState))")
                #expect(tightState?.elapsedHelp == elapsed.full && tightState?.elapsedAccessibilityLabel == elapsed.full)
                #expect(tightState?.visibleLatency == latency,
                        "\(language.rawValue) tight bar must keep latency '\(latency)'")
                #expect((tightState?.height ?? 99) <= FlayerMetrics.transportScrubberHeight + 4)

                // Without elapsed time (`startedAt == nil`) in tight bar: latency is still present!
                setLive(withElapsed: false)
                let noElapsedTight = observeTimeline(width: tight, inspectorOpen: false, expandedVolume: false)
                #expect(noElapsedTight?.visibleLatency == latency,
                        "\(language.rawValue) without elapsed time must never drop latency")
            }
        }

        await coordinator.shutdown()
        coordinator.library.close()
    }

    /// The live row as originally built before the non-zh-Hans layout changes (no preference, no extra sibling), without the
    /// live line, which has its own place above the row since 0.8.0: the reference for Simplified Chinese.
    private struct BaselineSimplifiedChineseLiveRow: View {
        let session: FlayerSession
        var body: some View {
            HStack(spacing: FlayerSpace.md) {
                HStack(spacing: FlayerSpace.xs) {
                    FlayerLiveDot()
                    Text(FL("直播中")).flayerFont(.caption).foregroundStyle(FlayerPalette.textPrimary)
                }
                if let latency = session.model.live?.latencySeconds {
                    Text(FlayerL10n.decimal(FL("延迟 %.1fs"), latency)).flayerFont(.time).foregroundStyle(FlayerPalette.textSecondary)
                }
                if let live = session.model.live, live.isReconnecting {
                    let status = live.reconnectAttempt > 0 ? FL("重连中（第 \(live.reconnectAttempt) 次）") : FL("重连中…")
                    Text(status)
                        .flayerFont(.caption).foregroundStyle(FlayerPalette.warning)
                        .flayerSingleLine(status).layoutPriority(1)
                } else if let started = session.model.live?.startedAt {
                    TimelineView(.periodic(from: .now, by: 60)) { context in
                        Text(FL("已开播 ") + FlayerFormat.liveElapsed(context.date.timeIntervalSince(started)))
                            .flayerFont(.caption).foregroundStyle(FlayerPalette.textSecondary)
                    }
                }
            }
            .frame(minHeight: RoomMetrics.playerLineHeight)
        }
    }

    @Test func simplifiedChineseLiveRowFitsExactlyLikeTheBaselineReference() async throws {
        let (coordinator, session, folder) = try makeIsolatedSession()
        defer { try? FileManager.default.removeItem(at: folder) }
        let platform = FlayerLivePlatformInfo(id: "bilibili", displayName: "Bilibili", brandColorHex: 0x00A1D6)

        func fitting<V: View>(_ view: V) -> NSSize {
            let host = NSHostingView(rootView: AnyView(view.flayerTextScaleRoot().flayerHostedRoot()))
            host.layoutSubtreeIfNeeded()
            return host.fittingSize
        }

        FlayerL10n.$override.withValue(.zhHans) {
            for (withElapsed, withLatency, reconnecting) in [(true, true, false), (false, true, false), (false, false, false), (true, false, false), (false, true, true)] {
                session.model.live = FlayerLiveState(
                    platform: platform, roomID: "1", roomTitle: "Live", streamer: "Host", viewerCount: 100,
                    startedAt: withElapsed ? Date().addingTimeInterval(-3 * 3600 - 9 * 60) : nil,
                    variants: [], selectedVariantID: nil, lines: [], selectedLineID: nil,
                    latencySeconds: withLatency ? 2.4 : nil,
                    reconnectAttempt: reconnecting ? 2 : 0, isReconnecting: reconnecting, danmakuAvailable: false
                )
                let real = fitting(LiveTimelineView(session: session))
                let reference = fitting(BaselineSimplifiedChineseLiveRow(session: session))
                #expect(real.width == reference.width && real.height == reference.height,
                        "zh live row (elapsed=\(withElapsed) latency=\(withLatency) reconnecting=\(reconnecting)): \(real) vs reference \(reference)")
                #expect(real.width > 0)
            }
        }

        await coordinator.shutdown()
        coordinator.library.close()
    }
}
