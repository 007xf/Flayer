import AppKit
import SwiftUI
import Testing
@testable import Flayer

/// Layout round 3 & 3b, group I: `" · "` joined values in the HUD and device card (I-S5, I2), one selection-independent pop-up width
/// and arrangement for the custom audio choice group (I-S6, I1), the balanced device-delay note with unified orphan predicate (I-C11,
/// I3), balanced surround-reason lines (I-C13a), and plain-Text fast path + memoized typesetting in the HUD (I4).
@Suite("Flayer audio inspector and HUD layout round 3", .serialized)
@MainActor struct FlayerAudioHUDRound3Tests {
    private static let languages: [FlayerL10n.Language] = [.ru, .de, .es, .fr, .ptBR, .ja, .ko, .en, .zhHant, .zhHans]

    private func inLanguage<T>(_ language: FlayerL10n.Language, _ body: @MainActor () throws -> T) rethrows -> T {
        try FlayerL10n.$override.withValue(language) { try body() }
    }

    private func settled<V: View>(_ view: V, width: CGFloat, height: CGFloat = 1400) -> NSHostingView<AnyView> {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: AnyView(
            view.frame(width: width, alignment: .topLeading)
                .flayerFamilyRoot(.onVideo)
                .background(Color.black)
        ))
        host.frame = NSRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        for _ in 0..<8 {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        host.layoutSubtreeIfNeeded()
        return host
    }

    private func bitmap(_ host: NSView) -> NSBitmapImageRep? {
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
        host.cacheDisplay(in: host.bounds, to: rep)
        return rep
    }

    // MARK: - I-S5 & I2: HUD " · " joined values

    /// The value width of the HUD card at its base width (`PlaybackInfoHUD.cardWidth` with no wider label column or piece).
    private static var hudValueWidth: CGFloat {
        FlayerMetrics.hudWidth - FlayerSpace.md * 2 - FlayerSpace.xxl - FlayerSpace.sm
    }

    @Test func hudValueLinesStayOneLineWhenTheyFitAndPackWholePiecesWhenTheyWrap() {
        let font = FlayerFit.nsFont(.mono)
        let short = ["eac3", "6 ch", "48000 Hz"]
        #expect(PlaybackInfoHUD.valueLines(of: short, font: font, available: 300) == ["eac3 · 6 ch · 48000 Hz"])

        // B5 / I-S5 / I2: when a value does not fit on one line, whole pieces are packed greedily; a line neither starts nor ends
        // with the separator, a piece is never split across lines, and the row takes at most ceil(total / available) + 1 lines.
        for language in [FlayerL10n.Language.fr, .de, .ru, .ja, .en, .es, .ptBR] {
            inLanguage(language) {
                let source = AudioEffectFixtureSource(device: AudioEffectFixtureSource.airPods, content: AudioEffectFixtureSource.film51)
                let pieces = source.inspectorState.hudEffectPieces
                for available: CGFloat in [220, 280, 300] {
                    let lines = PlaybackInfoHUD.valueLines(of: pieces, font: font, available: available)
                    for line in lines {
                        #expect(!line.hasPrefix("·") && !line.hasSuffix("·") && !line.hasPrefix(" ") && !line.hasSuffix(" "),
                                "\(language) @\(available): separator or space at the edge of \"\(line)\"")
                    }
                    // Every piece appears whole on exactly one line, in order.
                    var remaining = pieces.compactMap { $0 }
                    for line in lines {
                        var rest = Substring(line)
                        while !remaining.isEmpty, rest.hasPrefix(remaining[0]) {
                            rest = rest.dropFirst(remaining[0].count)
                            remaining.removeFirst()
                            if rest.hasPrefix(" · ") { rest = rest.dropFirst(3) }
                        }
                        #expect(rest.isEmpty, "\(language) @\(available): \"\(line)\" splits a piece")
                    }
                    #expect(remaining.isEmpty, "\(language) @\(available): lost pieces \(remaining)")
                    let total = FlayerFit.textWidth(pieces.compactMap { $0 }.joined(separator: " · "), font: font)
                    #expect(lines.count <= Int(ceil(total / available)) + 1, "\(language) @\(available): \(lines)")
                }
            }
        }

        // I2(b): literal " · " inside a single renderer string is kept as one piece, and the engine row packs whole pieces.
        let engineLines = PlaybackInfoHUD.valueLines(of: ["mpv", "mpv gpu-next · Metal", "Аппаратное декодирование"],
                                                     font: font, available: 290)
        #expect(engineLines.joined(separator: " · ").contains("mpv gpu-next · Metal"))
        for line in engineLines {
            #expect(!line.hasSuffix("·") && !line.hasPrefix("·"), "line: \(line)")
        }
        #expect(engineLines.count <= 3)
    }

    @Test func frenchHUDRowsPackTheirPiecesGreedily() {
        let font = FlayerFit.nsFont(.mono)
        inLanguage(.fr) {
            let video: [String?] = ["hevc", "Main 10", "3840×2160", FlayerL10n.decimal("%.3f fps", 23.976), "10 bit"]
            #expect(PlaybackInfoHUD.valueLines(of: video, font: font, available: Self.hudValueWidth)
                    == ["hevc · Main 10 · 3840×2160 · 23,976 fps", "10 bit"])
            let source = AudioEffectFixtureSource(device: AudioEffectFixtureSource.airPods, content: AudioEffectFixtureSource.film51)
            let effect = PlaybackInfoHUD.valueLines(of: source.inspectorState.hudEffectPieces, font: font, available: Self.hudValueWidth)
            #expect(effect == ["Intelligent", "Surround au casque + équilibrage léger du volume", "AirPods Pro (Bluetooth)"], "\(effect)")
        }
    }

    @Test func hudAndDeviceCaptionPreserveLiteralDotsInsideDeviceNamesAndRemoveOnlyLayoutSeparators() {
        let monoFont = FlayerFit.nsFont(.mono)
        let captionFont = FlayerFit.nsFont(.caption)
        let dottedDevice = AudioEffectFixtureSource.Device(name: "Desk · Speakers", automaticClass: .bluetoothHeadphones,
                                                           transport: .bluetooth, offset: 0.12)
        for language in [FlayerL10n.Language.en, .fr, .de, .ru] {
            inLanguage(language) {
                let source = AudioEffectFixtureSource(device: dottedDevice, content: AudioEffectFixtureSource.film51)
                source.measured = AudioMeasuredLoudness(shortTerm: -18.0, spread: 3)
                let state = source.inspectorState

                // HUD 音效 structured pieces: mode, active effect, and "Desk · Speakers (...)" as a single unsplit piece.
                #expect(state.hudEffectPieces.count == 3, "\(language): \(state.hudEffectPieces)")
                #expect(state.hudEffectPieces.last?.contains("Desk · Speakers") == true, "\(language): \(state.hudEffectPieces)")
                let wrappedEffect = PlaybackInfoHUD.valueLines(of: state.hudEffectPieces, font: monoFont, available: 280)
                #expect(wrappedEffect.count <= 3, "\(language): \(wrappedEffect)")
                #expect(wrappedEffect.last?.contains("Desk · Speakers") == true, "\(language): device piece stayed whole: \(wrappedEffect)")
                #expect(wrappedEffect.allSatisfy { !$0.hasPrefix("·") && !$0.hasSuffix("·") }, "\(language): \(wrappedEffect)")

                // HUD 响度 structured pieces: when wrapped, whole pieces are packed and no line starts or ends with a separator.
                let wrappedLoudness = PlaybackInfoHUD.valueLines(of: state.hudLoudnessPieces, font: monoFont, available: 220)
                #expect(wrappedLoudness.count <= 3, "\(language): \(wrappedLoudness)")
                for line in wrappedLoudness {
                    #expect(!line.hasPrefix("·") && !line.hasSuffix("·"), "\(language): loudness line kept a dangling separator: \(line)")
                }
            }
        }

        // Device caption: a literal " · " inside a structured part is never split, whether on line 1 or when narrow enough to split all parts.
        inLanguage(.en) {
            let parts = ["Bluetooth", "Recognized as Desk · Speakers", "Device delay +0.12 s"]
            let twoLine = AudioDeviceInspectorRow.captionLines(parts: parts, classOverridden: false, font: captionFont,
                                                               available: 260, language: .en)
            #expect(twoLine == ["Bluetooth\(AudioEffectController.captionSeparator)Recognized as Desk · Speakers", "Device delay +0.12 s"])
            let narrow = AudioDeviceInspectorRow.captionLines(parts: parts, classOverridden: false, font: captionFont,
                                                              available: 140, language: .en)
            #expect(narrow == parts, "narrow caption drops layout separators without splitting 'Desk · Speakers': \(narrow)")
        }
    }

    @Test func hudAudioEffectActivePieceAvoidsALoneLastWordInFrenchAndRussian() {
        let font = FlayerFit.nsFont(.mono)
        for (language, available) in [(FlayerL10n.Language.fr, CGFloat(304)), (.ru, CGFloat(290)), (.es, CGFloat(300))] {
            inLanguage(language) {
                let source = AudioEffectFixtureSource(device: AudioEffectFixtureSource.airPods, content: AudioEffectFixtureSource.film51)
                let active = source.inspectorState.hudEffectPieces.dropFirst().first ?? ""
                let natural = FlayerFit.titleBreak(active, font: font, width: available)
                if FlayerFit.isLoneLastWord(active, natural) {
                    let narrowed = FlayerFit.balancedTitleWidth(active, font: font, available: available)
                    #expect(narrowed != nil, "\(language): \"\(active)\" should find a balanced break")
                    if let narrowed {
                        let fixed = FlayerFit.titleBreak(active, font: font, width: narrowed)
                        #expect(!FlayerFit.isLoneLastWord(active, fixed) && fixed.lines == natural.lines, "\(language): \(fixed)")
                    }
                }
            }
        }
    }

    // MARK: - I-S5 & I2: Device caption

    @Test func deviceCaptionKeepsTransportAndRecognitionTogetherAndPutsDelayOnItsOwnLine() {
        let font = FlayerFit.nsFont(.caption)
        for language in Self.languages {
            inLanguage(language) {
                var airPods = AudioEffectFixtureSource.airPods
                airPods.offset = 0.12
                let source = AudioEffectFixtureSource(device: airPods, content: AudioEffectFixtureSource.film51)
                guard let device = source.inspectorState.device else { Issue.record("missing device"); return }
                let pill = InspectorFit.chipNaturalWidth(title: FL("完成"), hasSymbol: false, scale: 1)
                let room = InspectorFit.contentWidth(textScale: 1) - 30 - FlayerSpace.control * 2 - pill
                let lines = AudioDeviceInspectorRow.captionLines(parts: device.captionParts, classOverridden: device.classOverridden,
                                                                 font: font, available: room, language: language)
                if language == .zhHans {
                    #expect(lines == [device.caption], "Simplified Chinese stays unchanged")
                } else if FlayerFit.textWidth(device.caption, font: font) <= room {
                    #expect(lines.count == 1, "\(language): fits on one line -> stays one line")
                } else {
                    let head = device.captionParts.prefix(2).joined(separator: AudioEffectController.captionSeparator)
                    if FlayerFit.textWidth(head, font: font) <= room {
                        #expect(lines.count == 2, "\(language): transport+recognition on line 1, delay on line 2: \(lines)")
                        #expect(lines[0].contains("·"), "\(language): line 1 keeps transport · recognition: \(lines[0])")
                        #expect(!lines[0].hasSuffix("·") && !lines[1].contains("·"), "\(language): no dangling separator: \(lines)")
                    } else {
                        #expect(lines == device.captionParts, "\(language): head exceeds column so all three parts sit on their own lines without separators: \(lines)")
                        for line in lines {
                            #expect(!line.contains("·"), "\(language): no separator left in wrapped caption: \(line)")
                        }
                    }
                }
            }
        }
        // When everything fits (no delay on AirPods), non-Chinese languages also stay on one line.
        for language in [FlayerL10n.Language.en, .fr, .de, .ru, .ja] {
            inLanguage(language) {
                let source = AudioEffectFixtureSource(device: AudioEffectFixtureSource.airPods, content: AudioEffectFixtureSource.film51)
                guard let device = source.inspectorState.device else { return }
                let lines = AudioDeviceInspectorRow.captionLines(parts: device.captionParts, classOverridden: false, font: font,
                                                                 available: 240, language: language)
                #expect(lines == [device.caption], "\(language): \(lines)")
            }
        }
    }

    // MARK: - I-S6 & I1: Custom group pop-ups of one selection-independent width and arrangement

    @Test func customGroupPopupsAreSizedPerRowAtLeastTheSegmentedTrackMinimum() {
        let minimum = AudioEffectInspectorSection.segmentedTrackMinimum(scale: 1)
        #expect(minimum >= 90)
        for language in Self.languages {
            inLanguage(language) {
                let step = AudioEffectInspectorSection.customChoiceStep(textScale: 1)
                let widths = AudioEffectInspectorSection.customPopupWidths(textScale: 1)
                #expect(widths.taste >= minimum && widths.levels >= minimum, "\(language): \(widths) < \(minimum)")
                if [.zhHans, .zhHant, .ko].contains(language) {
                    #expect(step == .segmented, "\(language) keeps segmented controls")
                } else if language == .ru {
                    #expect(step == .stacked, "the longest label of all leaves no room for its pop-up beside it")
                } else {
                    #expect(step == .popupOnRow, "\(language) fits trailing pop-ups, each at its own row's width, on the row")
                }
            }
        }
    }

    @Test func customGroupPopupsNeverTruncateAnyValueInAnyLanguage() {
        _ = NSApplication.shared
        for scale: CGFloat in [1.0, 1.25] {
            for language in [FlayerL10n.Language.ru, .de, .fr, .es, .ptBR, .en] {
                inLanguage(language) {
                    let widths = AudioEffectInspectorSection.customPopupWidths(textScale: scale)
                    var candidates: [(title: String, popupWidth: CGFloat)] = AudioTasteEQ.allCases.map { ($0.title, widths.taste) }
                        + (AudioEffectLevel.allCases.map(\.title)
                            + [FL("关", context: "off, short"), AudioLoudnessChoice.light.title, AudioLoudnessChoice.strong.title, AudioLoudnessChoice.precise.title])
                            .map { ($0, widths.levels) }
                    if language == .fr { candidates.append(("Désact.", widths.levels)) }
                    for (candidate, popupWidth) in candidates {
                        let naturalHost = NSHostingView(rootView:
                            FlayerSegmentPopup(label: "x", selection: .constant(0), items: [(0, candidate), (1, "x")], form: .fullWidth)
                                .environment(\.flayerTextScale, scale)
                                .fixedSize(horizontal: true, vertical: true)
                        )
                        naturalHost.layoutSubtreeIfNeeded()
                        #expect(popupWidth >= naturalHost.fittingSize.width,
                                "\(language) scale \(scale) \"\(candidate)\": popupWidth \(popupWidth) < natural \(naturalHost.fittingSize.width)")
                    }
                }
            }
        }
    }

    private func isInked(_ rep: NSBitmapImageRep, x: Int, yFromTop: Int) -> Bool {
        let scaleX = CGFloat(rep.pixelsWide) / CGFloat(rep.size.width)
        let scaleY = CGFloat(rep.pixelsHigh) / CGFloat(rep.size.height)
        let px = min(max(Int((CGFloat(x) + 0.5) * scaleX), 0), rep.pixelsWide - 1)
        let py = min(max(Int((CGFloat(yFromTop) + 0.5) * scaleY), 0), rep.pixelsHigh - 1)
        guard let color = rep.colorAt(x: px, y: py)?.usingColorSpace(.sRGB) else { return false }
        return color.redComponent > 0.03 || color.greenComponent > 0.03 || color.blueComponent > 0.03
    }

    /// Scans the rendered custom section for the four custom pop-up capsule bands (Timbre, Night, Voice, Loudness), returning each
    /// band's `(minY, maxY, leadingX)` in points. Works for both inline trailing pop-ups and stacked full-width pop-ups.
    private func customPopupBands(in rep: NSBitmapImageRep, contentWidth: CGFloat, expectedLeading: CGFloat,
                                  stacked: Bool) -> [(minY: Int, maxY: Int, leadingX: Int)] {
        let probeRight = Int(contentWidth) - 6
        var rowPlateLeading: [Int?] = []
        for y in 0..<Int(rep.size.height) {
            guard isInked(rep, x: probeRight, yFromTop: y) else {
                rowPlateLeading.append(nil)
                continue
            }
            if stacked {
                guard isInked(rep, x: 6, yFromTop: y) else {
                    rowPlateLeading.append(nil)
                    continue
                }
                rowPlateLeading.append(0)
            } else {
                // The plates of one group have different widths now (Timbre has its own), so the scan runs from the trailing edge
                // to the plate's own edge: the gap between a row's label and its pop-up is never inked.
                let gapX = 2
                var x = probeRight
                while x > gapX && isInked(rep, x: x - 1, yFromTop: y) { x -= 1 }
                rowPlateLeading.append(x)
            }
        }
        var bands: [(minY: Int, maxY: Int, leadingX: Int)] = []
        var start: Int? = nil
        var leadings: [Int] = []
        let maxTrackHeight = Int(FlayerFit.segmentedTrackHeight) + 3
        for (y, lx) in rowPlateLeading.enumerated() {
            if let lx, Int(contentWidth) - lx >= 60 {
                if start == nil { start = y; leadings = [] }
                leadings.append(lx)
            } else if let s = start {
                let h = y - s
                if h >= 20 && (!stacked || h <= maxTrackHeight) {
                    let sorted = leadings.sorted()
                    bands.append((s, y - 1, sorted[sorted.count / 2]))
                }
                start = nil
            }
        }
        if let s = start {
            let h = rowPlateLeading.count - s
            if h >= 20 && (!stacked || h <= maxTrackHeight) {
                let sorted = leadings.sorted()
                bands.append((s, rowPlateLeading.count - 1, sorted[sorted.count / 2]))
            }
        }
        return bands
    }

    @Test func customGroupRendersOneAlignedPopupColumnInLongLanguages() {
        let contentWidth = InspectorFit.contentWidth(textScale: 1)
        for language in [FlayerL10n.Language.ru, .de, .fr, .es, .en, .ptBR] {
            inLanguage(language) {
                let source = AudioEffectFixtureSource(device: AudioEffectFixtureSource.airPods, content: AudioEffectFixtureSource.film51)
                source.settings.mode = .custom
                source.hasMedia = false
                source.settings.custom.taste = .cinema
                source.settings.custom.night = .off
                source.settings.custom.voice = .light
                source.settings.custom.loudness = .light
                let step = AudioEffectInspectorSection.customChoiceStep(textScale: 1)
                let stacked = step == .stacked
                let widths = AudioEffectInspectorSection.customPopupWidths(textScale: 1)
                let expectedWidth = stacked ? contentWidth : widths.levels
                let expectedLeading = contentWidth - (stacked ? contentWidth : max(widths.taste, widths.levels))
                let host = settled(
                    VStack(alignment: .leading, spacing: 0) {
                        AudioEffectInspectorSection(source: source, openAudioSettings: {})
                    },
                    width: contentWidth,
                    height: 800
                )
                #expect(host.fittingSize.width <= contentWidth + 0.5, "\(language): \(host.fittingSize)")
                guard let rep = bitmap(host) else { Issue.record("no bitmap"); return }
                let bands = customPopupBands(in: rep, contentWidth: contentWidth, expectedLeading: expectedLeading, stacked: stacked)
                #expect(bands.count >= 4, "\(language): expected 4 custom pop-up bands, got \(bands)")
                if bands.count >= 4 {
                    let customFour = Array(bands.suffix(4))
                    // Night, Voice and Normalization form one column; Timbre has its own width; all are trailing-aligned.
                    let xs = customFour.dropFirst().map(\.leadingX)
                    #expect((xs.max()! - xs.min()!) <= 1, "\(language): night, voice and normalization edges must match: \(customFour)")
                    for (index, band) in customFour.enumerated() {
                        let width = stacked ? contentWidth : (index == 0 ? widths.taste : widths.levels)
                        #expect(abs(CGFloat(band.leadingX) - (contentWidth - width)) <= 2.5,
                                "\(language): expected leading ~\(contentWidth - width) (width \(width), levels \(expectedWidth)), got \(band.leadingX)")
                        let bandHeight = band.maxY - band.minY + 1
                        #expect(bandHeight <= Int(FlayerFit.segmentedTrackHeight) + 3,
                                "\(language): every pop-up stays one track high (\(bandHeight) pt): \(band)")
                    }
                }
            }
        }
    }

    @Test func selectingAnyCustomOptionKeepsPopupWidthAndArrangementUnchanged() {
        let contentWidth = InspectorFit.contentWidth(textScale: 1)
        for language in [FlayerL10n.Language.fr, .de, .ru, .es] {
            inLanguage(language) {
                let source = AudioEffectFixtureSource(device: AudioEffectFixtureSource.airPods, content: AudioEffectFixtureSource.film51)
                source.settings.mode = .custom
                source.hasMedia = false
                source.settings.custom.taste = .cinema
                source.settings.custom.night = .off
                source.settings.custom.voice = .off
                source.settings.custom.loudness = .off

                let step = AudioEffectInspectorSection.customChoiceStep(textScale: 1)
                let stacked = step == .stacked
                let widths = AudioEffectInspectorSection.customPopupWidths(textScale: 1)
                let expectedLeading = contentWidth - (stacked ? contentWidth : max(widths.taste, widths.levels))

                let host = settled(
                    VStack(alignment: .leading, spacing: 0) {
                        AudioEffectInspectorSection(source: source, openAudioSettings: {})
                    },
                    width: contentWidth,
                    height: 800
                )
                let baselineHeight = host.fittingSize.height
                guard let initialRep = bitmap(host) else { Issue.record("no bitmap"); return }
                let baselineBands = Array(customPopupBands(in: initialRep, contentWidth: contentWidth,
                                                           expectedLeading: expectedLeading, stacked: stacked).suffix(4))
                #expect(baselineBands.count == 4, "\(language): baseline bands \(baselineBands)")

                @MainActor func assertUnchanged(_ description: String) {
                    for _ in 0..<6 {
                        host.layoutSubtreeIfNeeded()
                        RunLoop.main.run(until: Date().addingTimeInterval(0.015))
                    }
                    host.layoutSubtreeIfNeeded()
                    #expect(abs(host.fittingSize.height - baselineHeight) <= 1.0,
                            "\(language) (\(description)): height changed from \(baselineHeight) to \(host.fittingSize.height) (arrangement flipped)")
                    guard let rep = bitmap(host) else { Issue.record("no bitmap"); return }
                    let bands = Array(customPopupBands(in: rep, contentWidth: contentWidth,
                                                       expectedLeading: expectedLeading, stacked: stacked).suffix(4))
                    #expect(bands.count == 4, "\(language) (\(description)): expected 4 bands, got \(bands)")
                    for (lhs, rhs) in zip(baselineBands, bands) {
                        #expect(abs(lhs.leadingX - rhs.leadingX) <= 1,
                                "\(language) (\(description)): pop-up leading edge moved from \(lhs.leadingX) to \(rhs.leadingX)")
                    }
                }

                for taste in AudioTasteEQ.allCases {
                    source.editEffect { $0.taste = taste }
                    assertUnchanged("taste=\(taste)")
                }
                for level in AudioEffectLevel.allCases {
                    source.editEffect { $0.night = level }
                    assertUnchanged("night=\(level)")
                    source.editEffect { $0.voice = level }
                    assertUnchanged("voice=\(level)")
                }
                for loudness in [AudioLoudnessChoice.off, .light, .strong, .precise] {
                    source.editEffect { $0.loudness = loudness }
                    assertUnchanged("loudness=\(loudness)")
                }
            }
        }
    }

    // MARK: - I-C11 & I3: Device-delay note

    @Test func deviceDelayNoteKeepsFourLinesAndRemovesTheOrphanedTail() {
        let font = FlayerFit.nsFont(.caption)
        let panelTextWidth = InspectorFit.contentWidth(textScale: 1) - FlayerSpace.control * 2
        func note() -> String { FL("播放器已按系统报告的延迟补偿。声音和画面仍对不上时再微调。只用于这台设备，下次连接时自动套用。") }

        for language in [FlayerL10n.Language.en, .fr, .ru, .ja] {
            inLanguage(language) {
                let text = note()
                let natural = AudioDeviceInspectorRow.coreTextLines(text, font: font, width: panelTextWidth)
                #expect(natural.count == 4, "\(language): baseline is 4 lines (\(natural.count))")
                let chosen = AudioDeviceInspectorRow.balancedNoteWidth(text, font: font, available: panelTextWidth, language: language) ?? panelTextWidth
                let lines = AudioDeviceInspectorRow.coreTextLines(text, font: font, width: chosen)
                #expect(lines.count == 4, "\(language): stays 4 lines at width \(chosen): \(lines)")
                if let last = lines.last {
                    let lastWidth = FlayerFit.textWidth(last, font: font)
                    #expect(lastWidth >= chosen * 0.35, "\(language): last line \"\(last)\" (\(lastWidth) pt) is no longer orphaned in \(chosen) pt")
                }
            }
        }
        inLanguage(.zhHans) {
            #expect(AudioDeviceInspectorRow.balancedNoteWidth(note(), font: font, available: panelTextWidth, language: .zhHans) == nil)
        }
    }

    @Test func japaneseDeviceDelayNoteNeverBreaksInsideAKanjiOrKatakanaRun() {
        let font = FlayerFit.nsFont(.caption)
        let panelTextWidth = InspectorFit.contentWidth(textScale: 1) - FlayerSpace.control * 2
        inLanguage(.ja) {
            let text = FL("播放器已按系统报告的延迟补偿。声音和画面仍对不上时再微调。只用于这台设备，下次连接时自动套用。")
            #expect(text.contains("次回接続時"), "the real ja note: \(text)")
            let chosen = AudioDeviceInspectorRow.balancedNoteWidth(text, font: font, available: panelTextWidth, language: .ja) ?? panelTextWidth
            let lines = AudioDeviceInspectorRow.coreTextLines(text, font: font, width: chosen)
            #expect(!lines.contains { $0.hasSuffix("次") } && !lines.contains { $0.hasPrefix("回接続時") }, "\(chosen) pt: \(lines)")
            if chosen != panelTextWidth {
                #expect(!FlayerFit.japaneseBreaksInsideRun(lines), "a narrowed column is accepted only without a break inside a run: \(lines)")
            }
        }
        #expect(FlayerFit.japaneseBreaksInsideRun(["ご案内は次", "回接続時に"]))
        #expect(FlayerFit.japaneseBreaksInsideRun(["ダウン", "ロード"]))
        #expect(!FlayerFit.japaneseBreaksInsideRun(["ご案内は", "次回接続時に"]))
    }

    @Test func simplifiedChineseKeepsItsBaselineSharedFittingResults() {
        let font = FlayerFit.nsFont(.caption)
        // The widened CJK ranges (jamo, radicals, 々 〇 〻, supplementary-plane Han) apply outside Simplified Chinese only.
        for scalar in ["々", "〇", "〻", "𠮷", "⺀"] {
            let character = Character(scalar)
            #expect(!FlayerFit.isCJK(character, language: .zhHans), "zh-Hans keeps its original baseline range: \(scalar)")
            #expect(FlayerFit.isCJK(character, language: .ja), "ja uses the widened range: \(scalar)")
        }
        for character in ["中", "あ", "ア", "한", "，"] { #expect(FlayerFit.isCJK(Character(character), language: .zhHans)) }
        // "120 / MB" stays a plain break in Simplified Chinese (no detached-unit rule).
        let text = "已用 120 MB 磁盘空间，剩余 120 MB 可用于下载 120 MB 的模型文件"
        for width in stride(from: 60.0, through: 300.0, by: 3.0) {
            #expect(FlayerFit.titleBreak(text, font: font, width: CGFloat(width), language: .zhHans).detachedUnit == false)
        }
    }

    @Test func displayVariantsAreMemoisedPerTextStyleScaleAndLanguage() {
        let cache = FlayerDisplayVariantCache()
        let note = "ライブブラウザでプラットフォームを選択、名前を入れる"
        let first = cache.variants(note, style: .cardCaption, scale: 1, language: .ja)
        let measured = cache.measurements
        #expect(cache.variants(note, style: .cardCaption, scale: 1, language: .ja) == first)
        #expect(cache.measurements == measured, "a second body evaluation does not measure again")
        _ = cache.variants(note, style: .cardCaption, scale: 1.25, language: .ja)
        #expect(cache.measurements == measured + 1, "another scale is another entry")
        for index in 0..<(FlayerDisplayVariantCache.capacity + 20) {
            _ = cache.variants("テスト\(index)", style: .cardCaption, scale: 1, language: .ja)
        }
        #expect(cache.count <= FlayerDisplayVariantCache.capacity, "the cache stays bounded")
    }

    @Test func deviceDelayNoteAppliesSameOrphanPredicateTo90PercentShortcutInTraditionalChineseAt16x() {
        inLanguage(.zhHant) {
            let font = FlayerFit.nsFont(.caption, scale: 1.6)
            let available: CGFloat = 391
            let text = FL("播放器已按系统报告的延迟补偿。声音和画面仍对不上时再微调。只用于这台设备，下次连接时自动套用。")
            let natural = AudioDeviceInspectorRow.coreTextLines(text, font: font, width: available)
            let at90Width = floor(available * FlayerLineBreaks.orphanScale)
            let at90Lines = AudioDeviceInspectorRow.coreTextLines(text, font: font, width: at90Width)
            if let last90 = at90Lines.last {
                #expect(FlayerFit.textWidth(last90, font: font) < at90Width * 0.35,
                        "0.9 shortcut leaves a last line still below the 35% threshold")
            }
            let chosen = AudioDeviceInspectorRow.balancedNoteWidth(text, font: font, available: available, language: .zhHant)
            #expect(chosen == 347, "Traditional Chinese, 1.6x, 391 pt keeps its balanced column of 347 pt: \(String(describing: chosen))")
            // The same case through the layout (which now keeps the result in its cache): sizing and placement see 347 pt, for the
            // first and for a repeated proposal of the same width.
            let controller = NSHostingController(rootView: AnyView(
                AudioBalancedNoteLayout(text: text, scale: 1.6) { Text(text).font(FlayerTextStyle.caption.font(scale: 1.6)).fixedSize(horizontal: false, vertical: true) }
            ))
            let first = controller.sizeThatFits(in: CGSize(width: available, height: 20_000))
            let again = controller.sizeThatFits(in: CGSize(width: available, height: 20_000))
            #expect(first.width == 347 && again.width == 347, "layout width \(first.width) / \(again.width)")
            #expect(chosen != nil && chosen != at90Width, "must reject the 0.9 shortcut and search further: got \(String(describing: chosen))")
            if let chosen {
                let lines = AudioDeviceInspectorRow.coreTextLines(text, font: font, width: chosen)
                #expect(lines.count == natural.count, "keeps \(natural.count) lines at \(chosen) pt: \(lines)")
                if let last = lines.last {
                    let lastWidth = FlayerFit.textWidth(last, font: font)
                    #expect(lastWidth >= chosen * 0.35, "last line \(lastWidth) pt >= \(chosen * 0.35) pt: \(last)")
                    #expect(last.filter(FlayerFit.isVisibleCharacter).count > FlayerLineBreaks.orphanLimit)
                }
            }
        }
    }

    // MARK: - I-C13a: Surround reason line balanced break

    @Test func surroundReasonLinesUseTheBalancedBreak() {
        let font = FlayerFit.nsFont(.caption)
        let width = InspectorFit.contentWidth(textScale: 1)
        inLanguage(.es) {
            let reason = AudioEffectPolicy.surroundBlockText(.noProvider, deviceName: "AirPods Pro") ?? ""
            let natural = FlayerFit.titleBreak(reason, font: font, width: width)
            #expect(FlayerFit.isLoneLastWord(reason, natural), "Spanish no-data reason had a one-word last line ('Audio.')")
            let balancedWidth = FlayerFit.balancedTitleWidth(reason, font: font, available: width)
            #expect(balancedWidth != nil)
            if let balancedWidth {
                let fixed = FlayerFit.titleBreak(reason, font: font, width: balancedWidth)
                #expect(fixed.lines == natural.lines && fixed.lastLineWords >= 2, "Spanish reason now ends with 'Ajustes › Audio.': \(fixed)")
            }
        }
    }

    // MARK: - I4: HUD plain-Text fast path and memoized overflow typesetting

    @Test func hudRendersFittingValuesAsPlainTextAndReusesOverflowDecisionsAcrossPositionUpdates() throws {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-hud-r3b-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        FlayerSnapshotMode.isActive = true
        defer {
            FlayerSnapshotMode.isActive = false
            AudioEffectInspectorSources.stand = nil
            try? FileManager.default.removeItem(at: work)
        }
        try inLanguage(.fr) {
            let fixture = try FlayerRenderFixture(work: work)
            fixture.apply(.playing)
            var airPods = AudioEffectFixtureSource.airPods
            airPods.offset = 0.12
            let audioSource = AudioEffectFixtureSource(device: airPods, content: AudioEffectFixtureSource.film51)
            audioSource.measured = AudioMeasuredLoudness(shortTerm: -18, spread: 3)
            AudioEffectInspectorSources.stand = audioSource

            let memo = PlaybackInfoHUD.HUDLayoutMemo()
            let host = settled(PlaybackInfoHUD(session: fixture.session, memo: memo), width: PlaybackInfoHUD.maximumWidth, height: 600)
            #expect(host.fittingSize.height > 100)

            let font = FlayerFit.nsFont(.mono)
            // Known-fitting lines mark `fitsSingleLine == true` and create zero typesetters.
            let beforeFittingProbe = memo.typesetterCreations
            let fitting = memo.resolvedLines(for: ["18:42 / 44:10"], font: font, available: 300, scale: 1, language: .fr)
            #expect(fitting == [PlaybackInfoHUD.ResolvedLine(text: "18:42 / 44:10", fitsSingleLine: true,
                                                             shownText: "18:42 / 44:10", accessibilityLabel: nil, balancedWidth: nil)])
            #expect(memo.typesetterCreations == beforeFittingProbe)

            // Every overflowing piece resolved during the initial HUD render created at most one typesetter (reused across candidate
            // widths and across sizing + placement), and matches `FlayerFit.balancedTitleWidth` identically.
            let initialResolves = memo.overflowResolves
            let initialTypesetters = memo.typesetterCreations
            #expect(initialResolves >= 1, "French HUD has at least the overflowing audio-effect active piece")
            #expect(initialTypesetters == initialResolves, "one typesetter per unique overflowing piece: \(initialTypesetters) vs \(initialResolves)")

            let active = audioSource.inspectorState.hudEffectPieces.dropFirst().first ?? ""
            #expect(PlaybackInfoHUD.balancedWidthReusingTypesetter(active, font: font, available: 304)
                    == FlayerFit.balancedTitleWidth(active, font: font, available: 304))

            // Advancing playback position repeatedly must not re-measure or re-typeset overflowing HUD values.
            for offset in [1.0, 2.0, 5.0, 19.0, 65.0] {
                fixture.session.model.position += offset
                host.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                host.layoutSubtreeIfNeeded()
            }
            #expect(memo.overflowResolves == initialResolves, "position ticks re-resolved overflowing HUD pieces: \(memo.overflowResolves)")
            #expect(memo.typesetterCreations == initialTypesetters, "position ticks recreated typesetters: \(memo.typesetterCreations)")
        }
    }
}
