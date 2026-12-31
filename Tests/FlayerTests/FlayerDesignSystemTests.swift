import AppKit
import CryptoKit
import Foundation
import SwiftUI
import Testing
@testable import Flayer

/// The design-system layer of the second design language: surface type styles, tokens, the surface components, the mark and the
/// wordmark.
@Suite("Design system layer", .serialized)
@MainActor struct FlayerDesignSystemTests {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    // MARK: Type

    @Test func surfaceStylesHaveTheSpecifiedSizesAndWeights() {
        let expected: [(FlayerTextStyle, CGFloat, Font.Weight)] = [
            (.heroTitle, 30, .bold), (.emptyTitle, 28, .bold), (.sectionTitle, 20, .bold), (.rowLabel, 14, .regular),
            (.cardTitle, 14, .semibold), (.cardCaption, 12, .regular), (.eyebrow, 11, .medium), (.surfaceBody, 14, .regular),
            (.groupLabel, 12, .semibold),
        ]
        #expect(expected.count == FlayerTextStyle.surface.count)
        for (style, size, weight) in expected {
            #expect(style.pointSize(scale: 1) == size, "\(style)")
            #expect(style.weight == weight, "\(style)")
            #expect(style.font(scale: 1) == Font.system(size: size, weight: weight), "\(style)")
        }
        #expect(FlayerTextStyle.rowLabel.spec(emphasized: true).weight == .semibold)
        #expect(FlayerTextStyle.cardCaption.spec(emphasized: true).weight == .semibold, "chip labels")
        #expect(FlayerTextStyle.cardTitle.spec(emphasized: true).weight == .semibold)
        #expect(FlayerTextStyle.eyebrow.tracking == 0.08)
        #expect(FlayerTextStyle.surface.filter { $0 != .eyebrow }.allSatisfy { $0.tracking == 0 })
        #expect(FlayerTextStyle.eyebrow.spec.tracking == 0.08)
        // They scale with 界面文字大小 like the ramp.
        #expect(FlayerTextStyle.heroTitle.pointSize(scale: FlayerTextSize.largest.scale) == 45)
        #expect(FlayerTextStyle.cardCaption.pointSize(scale: FlayerTextSize.small.scale) == 11)
        for style in FlayerTextStyle.surface {
            #expect(style.pointSize(scale: 1) >= 11, "no text below 11 pt on surfaces")
        }
    }

    @Test func theOriginalRampDidNotMove() {
        #expect(FlayerTextStyle.ramp + FlayerTextStyle.surface + FlayerTextStyle.room == FlayerTextStyle.allCases)
        let sizes = FlayerTextStyle.ramp.map { $0.baseSize }
        #expect(sizes == [34, 15, 13, 13, 12, 11, 10, 12, 15, 11])
        let weights: [Font.Weight] = FlayerTextStyle.ramp.map(\.weight)
        #expect(weights == [.bold, .semibold, .semibold, .regular, .regular, .medium, .semibold, .medium, .semibold, .regular])
        #expect(FlayerTextStyle.ramp.allSatisfy { $0.tracking == 0 })
    }

    // MARK: Tokens

    @Test func tokensCarryTheSpecifiedNumbers() {
        #expect(FlayerRadius.control == 8 && FlayerRadius.sm == 10 && FlayerRadius.notice == 12 && FlayerRadius.md == 14 && FlayerRadius.hero == 18)
        #expect(FlayerRadius.iconTile == 11)
        #expect(FlayerRadius.panel == 18 && FlayerRadius.panel == FlayerRadius.hero && FlayerRadius.search == 9)
        #expect(FlayerRadius.segmentThumb == FlayerRadius.control - FlayerSpace.xxs, "the thumb's radius is the track's less its inset")
        #expect(FlayerMetrics.fieldHeight == 34 && FlayerMetrics.compactFieldHeight == 30 && FlayerMetrics.sheetFieldHeight == 34)
        #expect(FlayerMetrics.rowHeight == 34 && FlayerMetrics.rowHeightTwoLines == 44 && FlayerMetrics.rowGlyph == 17)
        #expect(FlayerMetrics.groupLabelTop == 16 && FlayerMetrics.groupLabelBottom == 6)
        #expect(FlayerMetrics.panelSurfaceOpacity == 1.0 && FlayerMetrics.panelDimLight == 0.20 && FlayerMetrics.panelDimDark == 0.40)
        #expect(FlayerMetrics.minimumTextSize == 11)
        #expect(FlayerMetrics.homeBackdropPixels == 96 && FlayerMetrics.homeBackdropBlur > 0)
        #expect(FlayerMetrics.sidebarRowHeight == 34 && FlayerMetrics.sidebarRowGlyph == 17)
        #expect(FlayerMetrics.actionIconTile == 38 && FlayerMetrics.actionCardPaddingVertical == 16 && FlayerMetrics.actionCardPaddingHorizontal == 18)
        #expect(FlayerMetrics.actionCardPaddingStacked == 20)
        #expect(FlayerMetrics.capsuleHeight == 34 && FlayerMetrics.capsulePadding == 16 && FlayerMetrics.chipHeight == 26)
        #expect(FlayerMetrics.posterAspect == 2.0 / 3.0 && FlayerMetrics.posterProgressHeight == 3 && FlayerMetrics.posterBadge == 18)
        #expect(FlayerMetrics.posterLiftScale == 1.03)
        #expect(FlayerShadow.poster == FlayerShadow(opacity: 0.14, radius: 16, y: 6))
        #expect(FlayerMetrics.sidebarBrandMark == 32 && FlayerMetrics.sidebarBrandGap == 5 && FlayerMetrics.homeSidebarTopInset == 56 && FlayerMetrics.sidebarBrandBottom == 16)
        #expect(FlayerMetrics.sidebarWordmarkType == 25)
        let stops = FlayerPalette.OnImage.heroScrimStops
        #expect(stops.map(\.location) == [0, 0.45, 0.72, 1])
    }

    // MARK: Components

    private func fitting<V: View>(_ view: V, width: CGFloat? = nil, scale: CGFloat = 1) -> CGSize {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: view.environment(\.flayerTextScale, scale).environment(\.colorScheme, .light).frame(width: width))
        host.layoutSubtreeIfNeeded()
        return host.fittingSize
    }

    @Test func componentsHaveTheSpecifiedHeights() {
        #expect(fitting(FlayerSidebarRow(symbol: "house", title: "Home", isSelected: true) {}, width: 208).height == 34)
        #expect(fitting(FlayerSidebarRow(symbol: "house", title: "Home") {}, width: 208).height == 34)
        #expect(fitting(FlayerCapsuleButton(title: "Resume", symbol: "play.fill", style: .surfacePrimary) {}).height == 34)
        for style in FlayerCapsuleButton.Style.allCases {
            #expect(fitting(FlayerCapsuleButton(title: "Start over", style: style) {}).height == 34, "\(style)")
            #expect(fitting(FlayerCapsuleButton(title: "Got it", style: style, size: .chip) {}).height == 26, "\(style) chip")
        }
        let card = fitting(FlayerActionCard(symbol: "folder", title: "Open", caption: "A folder plays as a whole") {}, width: 330)
        #expect(card.height >= 38 + 16 * 2 && card.height < 38 + 16 * 2 + 6, "icon tile (or the two text lines) plus 16 above and below: \(card)")
        let stacked = fitting(FlayerActionCard(symbol: "folder", title: "Open", caption: "Short", layout: .vertical) {}, width: 240)
        #expect(stacked.height > 38 + 20 * 2)
        // Larger interface text grows a row instead of clipping it.
        #expect(fitting(FlayerSidebarRow(symbol: "house", title: "Home") {}, width: 208, scale: 1.5).height >= 34)
    }

    @Test func aPosterTileKeepsAPortraitPosterWhateverTheImageShape() {
        let wide = NSImage(size: NSSize(width: 480, height: 270))
        let tall = NSImage(size: NSSize(width: 100, height: 400))
        let sizes = [nil, wide, tall].map { fitting(FlayerPosterTile(title: "Title", caption: "2019", image: $0, progress: 0.4) {}, width: 132) }
        #expect(sizes.allSatisfy { $0 == sizes[0] }, "the tile's size does not depend on the picture: \(sizes)")
        #expect(sizes[0].height >= 132 * 1.5, "the 2:3 poster alone is 198 pt high: \(sizes[0])")
        #expect(sizes[0].height < 132 * 1.5 + 60)
    }

    @Test func accessibilityValuesSayWhatWasWatched() {
        #expect(FlayerPosterTile.spokenValue(caption: "2019", progress: 0.35, isFinished: false) == "2019, " + FL("已看 \("35%")"))
        #expect(FlayerPosterTile.spokenValue(caption: nil, progress: nil, isFinished: true) == "已看完")
        #expect(FlayerPosterTile.spokenValue(caption: "2019", progress: 0, isFinished: false) == "2019")
    }

    @Test func aNoticeShowsAtMostTwoChips() {
        let three = (1...3).map { FlayerNoticeAction(title: "Chip \($0)") {} }
        let two = fitting(FlayerInlineNotice(text: "Text", actions: Array(three.prefix(2))), width: 600)
        let capped = fitting(FlayerInlineNotice(text: "Text", actions: three), width: 600)
        #expect(two == capped)
    }

    @Test func noticeStatusPaintAndVoiceOverAreIndependentOfTheHeading() {
        let cases: [(FlayerInlineNotice.Status, String, Color)] = [
            (.warning, "exclamationmark.triangle.fill", FlayerPalette.warning),
            (.error, "xmark.octagon.fill", FlayerPalette.live),
            (.success, "checkmark.circle.fill", FlayerPalette.success)
        ]
        for (status, symbol, tint) in cases {
            #expect(status.symbol == symbol)
            #expect(status.tint == tint)
            #expect(FlayerInlineNotice(text: "Body", status: status, title: "Title").spokenLabel == "Title\nBody")
            #expect(FlayerInlineNotice(text: "", status: status, title: "Title").spokenLabel == "Title")
            #expect(FlayerInlineNotice(text: "Body", status: status).spokenLabel == "Body")
        }
        let neutral = FlayerInlineNotice(text: "Body")
        #expect(neutral.status == nil && neutral.title == nil && !neutral.compact)
        #expect(neutral.spokenLabel == "Body")
    }

    @Test func compactNoticeFitsTheShortInspectorRetryAndStacksALongTranslation() {
        let retry = [FlayerNoticeAction(title: "重试") {}]
        let short = "无法读取本剧跳过点。"
        let compact = fitting(FlayerInlineNotice(text: short, actions: retry, status: .error, compact: true), width: 300)
        let regular = fitting(FlayerInlineNotice(text: short, actions: retry, status: .error), width: 300)
        #expect(compact.height == FlayerMetrics.chipHeight + 2 * FlayerMetrics.noticePaddingVertical)
        #expect(regular.height > compact.height)
        let long = "Die Sprungmarken dieser Serie konnten nicht gelesen werden."
        let buttons = [FlayerNoticeAction(title: "Erneut versuchen") {}]
        let message = fitting(FlayerInlineNotice(text: long, status: .error, compact: true), width: 300)
        let stacked = fitting(FlayerInlineNotice(text: long, actions: buttons, status: .error, compact: true), width: 300)
        #expect(stacked.height >= message.height + FlayerMetrics.chipHeight)
    }

    @Test func onlyWarningTrianglesUseTheWarningEmptyStateColour() {
        for name in ["exclamationmark.triangle", "exclamationmark.triangle.fill"] {
            #expect(FlayerEmptyState.symbolColor(name) == FlayerPalette.warning)
        }
        for name in ["star", "exclamationmark.circle", "xmark.octagon.fill"] {
            #expect(FlayerEmptyState.symbolColor(name) == FlayerPalette.accent)
        }
    }

    @Test func reduceMotionRemovesTheLiftAndTheFadeIn() {
        #expect(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: true) == nil)
        #expect(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: false) != nil)
    }

    // MARK: Foundation of the whole front end (stage C4)

    @Test func theButtonFamilyHasTwoSizesInEveryStyle() {
        let styles: [FlayerPillButton.Style] = [.prominent, .secondary, .ghost, .destructive, .destructiveConfirm]
        for style in styles {
            for enabled in [true, false] {
                let regular = fitting(FlayerPillButton(title: "Start over", symbol: "play.fill", style: style, isEnabled: enabled) {})
                let compact = fitting(FlayerPillButton(title: "Start over", symbol: "play.fill", style: style, size: .compact, isEnabled: enabled) {})
                #expect(regular.height == 34 && regular.height == FlayerMetrics.capsuleHeight, "\(style) enabled \(enabled)")
                #expect(compact.height == 26 && compact.height == FlayerMetrics.chipHeight, "\(style) compact enabled \(enabled)")
            }
        }
        // 16 pt padding either side of the label at regular size, 12 at compact.
        let label = fitting(Text("Start over").flayerFont(.cardTitle)).width
        #expect(abs(fitting(FlayerPillButton(title: "Start over") {}).width - (label + 32)) < 1)
        let small = fitting(Text("Start over").flayerFont(.cardCaption, emphasized: true)).width
        #expect(abs(fitting(FlayerPillButton(title: "Start over", size: .compact) {}).width - (small + 24)) < 1)
    }

    @Test func wrappingPillsMatchBothPillSizesAndGrowForALongTitle() {
        let icon = "arrow.counterclockwise"
        let regular = fitting(FlayerWrappingPillButton(title: "Forget", symbol: icon) {})
        let compact = fitting(FlayerWrappingPillButton(title: "Forget", symbol: icon, size: .compact) {})
        #expect(regular == fitting(FlayerPillButton(title: "Forget", symbol: icon) {}))
        #expect(compact == fitting(FlayerPillButton(title: "Forget", symbol: icon, size: .compact) {}))
        let wrapped = fitting(FlayerWrappingPillButton(title: "Выбор звука и субтитров для сериала", symbol: icon,
                                                       style: .ghost, size: .compact) {}, width: 180)
        #expect(wrapped.height > compact.height)
    }

    @Test func aDisabledButtonIsClearOnlyForGhostAndKeepsTertiaryText() {
        for style in [FlayerPillButton.Style.prominent, .secondary, .ghost, .destructive, .destructiveConfirm] {
            for hovering in [false, true] {
                let expected: FlayerPillButton.Paint = style == .ghost ? .clear : .token(.selectedFill)
                #expect(FlayerPillButton.fillPaint(style: style, isEnabled: false, isHovering: hovering) == expected, "\(style)")
            }
            #expect(FlayerPillButton.textPaint(style: style, isEnabled: false) == .token(.textTertiary), "\(style)")
        }
        #expect(FlayerPillButton.fillPaint(style: .prominent, isEnabled: true, isHovering: false) == .token(.prominentFill))
        #expect(FlayerPillButton.textPaint(style: .prominent, isEnabled: true) == .token(.onProminent))
        #expect(FlayerPillButton.fillPaint(style: .secondary, isEnabled: true, isHovering: false) == .token(.selectedFill))
        #expect(FlayerPillButton.fillPaint(style: .secondary, isEnabled: true, isHovering: true) == .token(.controlHover))
        #expect(FlayerPillButton.fillPaint(style: .ghost, isEnabled: true, isHovering: false) == .clear)
        #expect(FlayerPillButton.fillPaint(style: .ghost, isEnabled: true, isHovering: true) == .token(.quietFill))
        #expect(FlayerPillButton.fillPaint(style: .destructive, isEnabled: true, isHovering: false) == .token(.selectedFill))
        #expect(FlayerPillButton.textPaint(style: .destructive, isEnabled: true) == .live, "destructive: the secondary fill with the destructive text colour")
        #expect(FlayerPillButton.fillPaint(style: .destructiveConfirm, isEnabled: true, isHovering: false) == .live, "the red fill is only for the confirming button")
        // The capsule of the home screen follows the same rule (it no longer fades the accent).
        #expect(fitting(FlayerCapsuleButton(title: "Resume", style: .surfacePrimary, isEnabled: false) {}).height == 34)
    }

    @Test func theSelectionAndFieldFillsHaveTheSpecifiedStrengths() {
        typealias C = FlayerContrastTests
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            let label = name == "light" ? 0.0 : 1.0
            func alpha(_ role: FlayerToken.Role, _ family: FlayerFamily) -> Double {
                C.resolve(FlayerPalette.color(role, family: family, increasedContrast: false), appearance).a
            }
            func value(_ role: FlayerToken.Role, _ family: FlayerFamily) -> Double {
                C.resolve(FlayerPalette.color(role, family: family, increasedContrast: false), appearance).r
            }
            // On surfaces: the label colour (black in light, white in dark) at 8 % selected, 12 % hovered, 5 % at rest and in a field.
            #expect(abs(alpha(.selectedFill, .surface) - 0.08) < 0.005 && value(.selectedFill, .surface) == label, "\(name)")
            #expect(abs(alpha(.controlHover, .surface) - 0.12) < 0.005, "\(name)")
            #expect(abs(alpha(.quietFill, .surface) - 0.05) < 0.005, "\(name)")
            #expect(abs(alpha(.field, .surface) - 0.05) < 0.005 && value(.field, .surface) == label, "\(name): a field is the label colour at 5 %")
            // Over video: white at 12 % selected, 18 % hovered, 10 % in a field.
            #expect(abs(alpha(.selectedFill, .onVideo) - 0.12) < 0.005 && value(.selectedFill, .onVideo) == 1, "\(name)")
            #expect(abs(alpha(.controlHover, .onVideo) - 0.18) < 0.005, "\(name)")
            #expect(abs(alpha(.field, .onVideo) - 0.10) < 0.005 && value(.field, .onVideo) == 1, "\(name)")
        }
        // Text keeps 4.5:1 on the hover fill as well.
        for (label, name) in C.appearances {
            let increased = label.hasSuffix("contrast")
            let background = C.resolve(FlayerPalette.Surface.nsBackground, name)
            let fill = C.resolve(FlayerPalette.color(.controlHover, family: .surface, increasedContrast: increased), name).over(background)
            let text = C.resolve(FlayerPalette.color(.text, family: .surface, increasedContrast: increased), name).over(fill)
            #expect(C.ratio(text, fill) >= 4.5, "\(label)")
        }
    }

    @Test func thePanelDimIsBlackAtTwentyAndFortyPercent() {
        typealias C = FlayerContrastTests
        let light = C.resolve(FlayerPalette.panelDim, .aqua), dark = C.resolve(FlayerPalette.panelDim, .darkAqua)
        #expect(light.r == 0 && abs(light.a - 0.20) < 0.005)
        #expect(dark.r == 0 && abs(dark.a - 0.40) < 0.005)
    }

    @Test func rowsAreThirtyFourHighOnOneLineAndFortyFourWithASecondLine() {
        let one = fitting(FlayerRow(title: "Subtitle track", symbol: "captions.bubble") {}, width: 300)
        let selected = fitting(FlayerRow(title: "Subtitle track", symbol: "captions.bubble", isSelected: true) {}, width: 300)
        let two = fitting(FlayerRow(title: "Subtitle track", subtitle: "English · SRT", symbol: "captions.bubble") {}, width: 300)
        #expect(one.height == 34 && selected.height == 34 && two.height == 44, "\(one) \(selected) \(two)")
        #expect(fitting(FlayerRow(title: "Subtitle track", symbol: "captions.bubble") {}, width: 300, scale: 1.5).height >= 34)
    }

    @Test func aGroupLabelIsTwelvePointsWithSixteenAboveAndSixBelow() {
        let label = fitting(FlayerSectionHeader(title: "Audio"), width: 300)
        let text = fitting(Text("Audio").flayerFont(.groupLabel)).height
        #expect(abs(label.height - (text + 16 + 6)) < 1, "\(label) text \(text)")
        #expect(FlayerTextStyle.groupLabel.pointSize(scale: 1) == 12 && FlayerTextStyle.groupLabel.weight == .semibold)
    }

    @Test func aTrailingChipDoesNotMoveTheGroupTitleOrGrowItsHeader() {
        let title = "本剧跳过点"
        let plain = FlayerSectionHeader(title: title)
        let chip = FlayerPillButton(title: "清除", style: .ghost, size: .compact) {}
        let withAction = FlayerSectionHeader(title: title, trailing: AnyView(chip))
        // A top-aligned baseline ruler makes the title's first baseline measurable through fitting height.
        // A spacer of the real chip's size has no text baseline of its own.
        func baseline(_ header: FlayerSectionHeader) -> CGFloat {
            fitting(HStack(alignment: .firstTextBaseline, spacing: 0) {
                header
                Color.clear.frame(width: 1, height: 100).alignmentGuide(.firstTextBaseline) { _ in 0 }
            }, width: 300).height - 100
        }
        let size = fitting(chip)
        let probe = FlayerSectionHeader(title: title, trailing: AnyView(Color.clear.frame(width: size.width, height: size.height)))
        #expect(fitting(withAction, width: 300) == fitting(plain, width: 300))
        #expect(baseline(plain) > FlayerMetrics.groupLabelTop)
        #expect(baseline(probe) == baseline(plain))
    }

    @Test func anEmptyStateIsOneBlockAndFillsASheetToItsMinimumHeight() {
        let plain = fitting(FlayerEmptyState(symbol: "star", title: "No favourites yet", message: "Add one while playing"), width: 400)
        #expect(plain.height >= 38 + 20 + 14 + 12, "the icon square, the title and the caption: \(plain)")
        let sheet = fitting(FlayerEmptyState(symbol: "star", title: "No favourites yet", message: "Add one while playing", minHeight: FlayerMetrics.emptyStateMinHeight), width: 400)
        #expect(sheet.height >= 220, "\(sheet)")
    }

    @Test(arguments: [FlayerL10n.Language.de, .ru])
    func creatorEmptyStateWrapsOnlyTheMessageAtReadableWidth(_ language: FlayerL10n.Language) {
        FlayerL10n.$override.withValue(language) {
            // vod-creators-empty uses the adaptive block. Measure its large form without
            // the GeometryReader so the host reports the content height, not the page height.
            let message = FL("创作者是你常看的人或频道的主页；订阅链接是任何 RSS 或 Atom 地址。Flayer 不带任何内置地址。")
            let state = FlayerEmptyState(symbol: "person.2", title: FL("还没有关注的创作者或订阅链接"),
                                         message: message, actionTitle: FL("添加创作者…"), action: {}, scale: .large,
                                         secondActionTitle: FL("添加订阅链接…"), secondAction: {})
            var withoutMessage = state
            withoutMessage.message = nil
            let caption = FlayerShortText(text: message, style: .surfaceBody).multilineTextAlignment(.center)
            let singleLine = fitting(caption.fixedSize())
            let wide = 1100 - 2 * FlayerSpace.xl
            #expect(singleLine.width > 480 && singleLine.width < wide - 2 * FlayerSpace.lg)
            for width: CGFloat in [wide, 480] {
                let readable = min(480, width - 2 * FlayerSpace.lg)
                let wrapped = fitting(caption.fixedSize(horizontal: false, vertical: true), width: readable)
                let height = fitting(state, width: width).height - fitting(withoutMessage, width: width).height
                #expect(wrapped.height > singleLine.height)
                #expect(abs(height - FlayerSpace.xxs - wrapped.height) <= 1, "\(language) at \(width) pt: \(height), expected all \(wrapped.height) pt of text plus spacing")
            }
        }
    }

    @Test func largeEmptyStateFitsJustPastThresholdAndAtLargestTextSize() throws {
        let shortMessage = "Add one while playing."
        let longMessage = String(repeating: "A very long explanatory sentence describing what belongs in this empty space and how to add items here. ", count: 5)

        func measureDrawn(_ state: FlayerEmptyState, container: CGSize, scale: CGFloat) -> (block: CGRect?, tile: CGRect?) {
            final class Frames: @unchecked Sendable { var values: [String: CGRect] = [:] }
            let frames = Frames()
            let root = state
                .frame(width: container.width, height: container.height)
                .coordinateSpace(name: "flayerLayoutProbe")
                .environment(\.flayerLayoutProbe) { id, rect in frames.values[id] = rect }
                .environment(\.flayerTextScale, scale)
                .flayerHostedRoot()
            let host = NSHostingView(rootView: root)
            host.frame = NSRect(origin: .zero, size: container)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host
            for _ in 0..<4 {
                host.layoutSubtreeIfNeeded()
                _ = RunLoop.main.run(mode: .default, before: .distantPast)
            }
            return (frames.values["emptyState.block"], frames.values["emptyState.tile"])
        }

        // Short message at 490x330 chooses the large rung (64 pt icon tile) and fits cleanly for both .large and .adaptive.
        for emptyScale in [FlayerEmptyState.Scale.large, .adaptive] {
            let shortState = FlayerEmptyState(symbol: "film", title: "时轨之门", message: shortMessage,
                                              actionTitle: "添加", action: {}, scale: emptyScale)
            let measured = measureDrawn(shortState, container: CGSize(width: 490, height: 330), scale: FlayerTextSize.standard.scale)
            let block = try #require(measured.block)
            let tile = try #require(measured.tile)
            #expect(block.height <= 330 + 0.5 && block.minY >= -0.5 && block.maxY <= 330 + 0.5,
                    "short \(emptyScale) block \(block) must fit inside 490x330")
            #expect(abs(tile.width - FlayerMetrics.emptyTileLarge) <= 0.5,
                    "short \(emptyScale) at 490x330 should pick the large rung (tile \(tile.width), expected \(FlayerMetrics.emptyTileLarge))")
        }

        // Below 480x320, .adaptive chooses the small rung (44 pt icon tile).
        let belowThreshold = FlayerEmptyState(symbol: "film", title: "时轨之门", message: shortMessage,
                                              actionTitle: "添加", action: {}, scale: .adaptive)
        let smallMeasured = measureDrawn(belowThreshold, container: CGSize(width: 460, height: 300), scale: FlayerTextSize.standard.scale)
        let smallTile = try #require(smallMeasured.tile)
        #expect(abs(smallTile.width - FlayerMetrics.actionIconTile) <= 0.5,
                ".adaptive below 480x320 must pick the small rung (tile \(smallTile.width), expected \(FlayerMetrics.actionIconTile))")

        // Long message just past 480x320 and at largest text scale must fall back off the large rung and fit the drawn block strictly inside the container.
        for scale in [FlayerTextSize.standard.scale, FlayerTextSize.largest.scale] {
            for container in [CGSize(width: 480, height: 320), CGSize(width: 490, height: 330)] {
                for emptyScale in [FlayerEmptyState.Scale.large, .adaptive] {
                    let state = FlayerEmptyState(symbol: "person.2", title: "星环战记", message: longMessage,
                                                 actionTitle: "添加创作者…", action: {}, scale: emptyScale,
                                                 secondActionTitle: "添加订阅链接…", secondAction: {})
                    let measured = measureDrawn(state, container: container, scale: scale)
                    let block = try #require(measured.block, "scale=\(emptyScale) textScale=\(scale) container=\(container)")
                    let tile = try #require(measured.tile, "scale=\(emptyScale) textScale=\(scale) container=\(container)")
                    #expect(block.height <= container.height + 0.5 && block.minY >= -0.5 && block.maxY <= container.height + 0.5,
                            "scale=\(emptyScale) textScale=\(scale) container=\(container): drawn block \(block) overflowed container")
                    #expect(abs(tile.width - FlayerMetrics.actionIconTile) <= 0.5,
                            "scale=\(emptyScale) textScale=\(scale) container=\(container): long message must fall back to small rung (tile \(tile.width))")
                }
            }
        }
    }

    @Test func emptyStateAttachesHelpTooltipOnlyOnTruncatedFallbackRung() throws {
        func countHelpViews(in value: Any, depth: Int = 0) -> Int {
            guard depth < 24 else { return 0 }
            let typeName = String(describing: type(of: value))
            var count = typeName.hasPrefix("HelpView<") ? 1 : 0
            for child in Mirror(reflecting: value).children {
                count += countHelpViews(in: child.value, depth: depth + 1)
            }
            return count
        }

        // Locate the ViewThatFits tuple inside a view hierarchy so we can assert per-rung .help placement.
        func findTupleChildren(in value: Any, depth: Int = 0) -> [Any]? {
            guard depth < 16 else { return nil }
            let mirror = Mirror(reflecting: value)
            if mirror.displayStyle == .tuple {
                return mirror.children.map(\.value)
            }
            for child in mirror.children {
                if let found = findTupleChildren(in: child.value, depth: depth + 1) { return found }
            }
            return nil
        }

        let shortMessage = "Add one while playing."
        let small = FlayerEmptyState(symbol: "film", title: "时轨之门", message: shortMessage, scale: .small)
        #expect(countHelpViews(in: small.body) == 0,
                "small empty state must not attach a redundant .help tooltip")

        let large = FlayerEmptyState(symbol: "film", title: "时轨之门", message: shortMessage, actionTitle: "添加", action: {}, scale: .large)
        let rungs = try #require(findTupleChildren(in: large.body), "large empty state uses a 3-rung ViewThatFits ladder")
        #expect(rungs.count == 3)
        #expect(countHelpViews(in: rungs[0]) == 0, "large full-message rung must not attach .help")
        #expect(countHelpViews(in: rungs[1]) == 0, "small full-message fallback rung must not attach .help")
        #expect(countHelpViews(in: rungs[2]) == 1, "only the final truncated fallback rung attaches .help")
    }

    @Test func aFloatingPanelHasNoMaterialDecisionOutsideTheGlassModifier() throws {
        // The one place that decides what a panel over the home surface is made of is `FlayerGlassModifier.surface`.
        let root = Self.root.appendingPathComponent("Sources/Flayer/Flayer")
        let glass = try String(contentsOf: root.appendingPathComponent("DesignSystem/FlayerGlass.swift"), encoding: .utf8)
        #expect(glass.contains("panelSurfaceOpacity") && glass.contains("regularMaterial"))
        for file in ["Overlays/OverlayHostView.swift", "Features/NASBrowserView.swift"] {
            let text = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
            #expect(text.contains("cornerRadius: FlayerRadius.panel"), "\(file): a floating panel has radius 18")
            #expect(!text.contains("Material"), "\(file): no panel picks its own material")
        }
        // Search, the palette and quick search are words on the ground: no panel at all.
        for file in ["Overlays/MediaSearchView.swift", "Overlays/CommandPaletteView.swift", "Features/QuickSearchView.swift", "Features/BrowserPanels.swift"] {
            let text = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
            #expect(!text.contains("flayerGlass(") && !text.contains("Material") && !text.contains("FlayerRadius.panel"), "\(file) draws a panel")
        }
        let host = try String(contentsOf: root.appendingPathComponent("Overlays/OverlayHostView.swift"), encoding: .utf8)
        #expect(host.contains("FlayerOverlayDim()"), "the dim behind an overlay follows the family")
    }

    @Test func theRadiiOfTheSharedComponentsAreTheNamedOnes() throws {
        // 4, 6 (as a standalone radius), 20, 24 and 26 are gone from the shared components.
        let root = Self.root.appendingPathComponent("Sources/Flayer/Flayer/DesignSystem")
        for file in ["FlayerComponents.swift", "FlayerSurfaceComponents.swift"] {
            let text = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
            for token in ["FlayerRadius.xxs", "FlayerRadius.xs", "FlayerRadius.lg", "FlayerRadius.xl", "FlayerRadius.transport"] {
                #expect(!text.contains(token), "\(file) uses \(token)")
            }
        }
    }

    // MARK: Contrast

    /// Text on the quiet fills, composited over the window background, in both appearances with and without Increase Contrast.
    @Test func textOnTheQuietFillsMeetsFourAndAHalfToOne() {
        typealias C = FlayerContrastTests
        for (label, name) in C.appearances {
            let increased = label.hasSuffix("contrast")
            let background = C.resolve(FlayerPalette.Surface.nsBackground, name)
            for (fillName, role) in [("quietFill", FlayerToken.Role.quietFill), ("selectedFill", .selectedFill)] {
                let fill = C.resolve(FlayerPalette.color(role, family: .surface, increasedContrast: increased), name).over(background)
                for (textName, text) in [("text", FlayerToken.Role.text), ("textSecondary", .textSecondary)] {
                    let fg = C.resolve(FlayerPalette.color(text, family: .surface, increasedContrast: increased), name).over(fill)
                    let ratio = C.ratio(fg, fill)
                    #expect(ratio >= 4.5, "\(label): \(textName) on \(fillName) is \(ratio)")
                }
            }
        }
    }

    @Test func onImageButtonsAreLegible() {
        typealias C = FlayerContrastTests
        let primary = C.ratio(C.resolve(FlayerPalette.OnImage.primaryText, .darkAqua).over(.white), .white)
        #expect(primary >= 4.5, "dark text on the white primary button is \(primary)")
        // White on the secondary's 16 % white over the scrim's darkest stop (74 % black) over a white poster.
        let ground = C.RGB(r: 0, g: 0, b: 0, a: 0.74).over(.white)
        let fill = C.RGB(r: 1, g: 1, b: 1, a: 0.16).over(ground)
        #expect(C.ratio(.white, fill) >= 4.5, "white on the secondary button over a white poster at the left of the scrim: \(C.ratio(.white, fill))")
    }

    @Test func whiteOnTheAccentFill() {
        typealias C = FlayerContrastTests
        for (label, name) in C.appearances where label == "light" || label == "dark" {
            let accent = C.resolve(FlayerPalette.Surface.nsAccent, name)
            print("white on accent (\(label)): \(C.ratio(.white, accent))")
            #expect(C.ratio(.white, accent) >= 3.0, "\(label): bold 14 pt text counts as large text, 3:1")
        }
    }

    // MARK: Brand mark

    @Test func theMarkUsesTheSimplifiedCutAtTwentyEightPointsAndBelow() {
        #expect(FlayerBrandCut.cut(forSize: 16) == .simple && FlayerBrandCut.cut(forSize: 28) == .simple)
        #expect(FlayerBrandCut.cut(forSize: 29) == .full && FlayerBrandCut.cut(forSize: 104) == .full)
    }

    @Test func theMarkFilesAreThePreparedOnesAndLoadOnce() throws {
        let branding = Self.root.appendingPathComponent("Sources/Flayer/Resources/Branding")
        let pinned: [String: String] = ["FlayerMark-Full.png": "b8109cd7c211a4d3865d2b09bac1cb241beeed27001e2ed811e66cd067c02c4c",
                                        "FlayerMark-Simple.png": "190d55f42a51121298ee8e5a65820abd79984b48127dafa87a8206614bd5a51f"]
        for (file, hash) in pinned {
            let data = try Data(contentsOf: branding.appendingPathComponent(file))
            #expect(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == hash, "\(file) must stay as supplied")
        }
        let store = FlayerBrandImageStore()
        for cut in FlayerBrandCut.allCases {
            let source = try #require(store.source(cut))
            #expect(source.width == 1024 && source.height == 1024)
            #expect(source.alphaInfo != .none && source.alphaInfo != .noneSkipLast && source.alphaInfo != .noneSkipFirst, "real transparency")
        }
        _ = store.rendition(.full, pixels: 80); _ = store.rendition(.full, pixels: 264); _ = store.rendition(.simple, pixels: 56)
        #expect(store.decodeCount == 2, "each cut is decoded once")
        #expect(store.rendition(.full, pixels: 80)?.width == 80)
        #expect(store.rendition(.full, pixels: 5000)?.width == 1024, "never enlarged")
    }

    @Test func theVectorMarkIsTheFallbackWhenTheResourceCannotBeLoaded() {
        let store = FlayerBrandImageStore()
        store.locate = { _ in nil }
        #expect(!store.isAvailable(.full) && !store.isAvailable(.simple))
        #expect(store.rendition(.full, pixels: 80) == nil)
        #expect(FlayerBrandMark().path(in: CGRect(x: 0, y: 0, width: 40, height: 40)).isEmpty == false)
    }

    @Test func bothMarkFilesArePackagedWithTheTarget() {
        for cut in FlayerBrandCut.allCases {
            #expect(FlayerBrandImageStore.shared.locate(cut) != nil, "\(cut.resourceName).png is in the resource bundle")
        }
    }

    // MARK: Wordmark

    @Test func theCommittedOutlineIsWellFormed() {
        for cut in FlayerWordmarkCut.allCases {
            let data = cut.data
            #expect(data.advance > 2 && data.advance < 3)
            #expect(data.baseline > 0.5 && data.baseline < 1 && data.capHeight > 0.4 && data.xHeight < data.capHeight)
            #expect(data.lineBox > 1)
            let perOp: [Int: Int] = [0: 1, 1: 1, 2: 2, 3: 3, 4: 0]
            #expect(data.points.count == data.ops.reduce(0) { $0 + 2 * (perOp[$1] ?? -1000) })
            #expect(data.ops.filter { $0 == 4 }.count >= 6, "at least one closed contour per letter")
            let xs = stride(from: 0, to: data.points.count, by: 2).map { data.points[$0] }
            let ys = stride(from: 1, to: data.points.count, by: 2).map { data.points[$0] }
            #expect(xs.min()! > -0.1 && xs.max()! < data.advance + 0.1 && ys.min()! > -0.05 && ys.max()! < 1.05)
            let bounds = data.path(in: CGRect(x: 0, y: 0, width: 100, height: 100)).boundingRect
            #expect(bounds.width > 100 * data.advance * 0.85 && bounds.height > 100 * data.capHeight)
        }
        #expect(FlayerWordmarkData.small != FlayerWordmarkData.large, "two optical sizes")
    }

    @Test func theWordmarkScalesToACapHeight() {
        let view = FlayerWordmark(cut: .small, capHeight: 20)
        #expect(abs(view.boxHeight * CGFloat(FlayerWordmarkData.small.capHeight) - 20) < 0.001)
        #expect(abs(FlayerWordmark.capHeight(typeSize: 27, cut: .small) - 27 * 0.7) < 1.5, "a cap height near 0.7 em")
    }

    /// Gated on FLAYER_WORDMARK_FONT naming the font file: the committed outline is what the generator makes.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FLAYER_WORDMARK_FONT"] != nil))
    func theCommittedOutlineEqualsTheGeneratorsOutput() throws {
        let font = try #require(ProcessInfo.processInfo.environment["FLAYER_WORDMARK_FONT"])
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("wordmark-\(UUID().uuidString).swift")
        defer { try? FileManager.default.removeItem(at: out) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/swift")
        process.arguments = [Self.root.appendingPathComponent("scripts/generate-wordmark.swift").path, "--font", font, "--out", out.path]
        let errors = Pipe()
        process.standardError = errors
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "\(String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))")
        let generated = try String(contentsOf: out, encoding: .utf8)
        let committed = try String(contentsOf: Self.root.appendingPathComponent("Sources/Flayer/Flayer/DesignSystem/FlayerWordmarkOutline.swift"), encoding: .utf8)
        #expect(generated == committed)
    }

    @Test func theGeneratorRefusesAFileThatIsNotThePinnedFont() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/swift")
        let script = Self.root.appendingPathComponent("scripts/generate-wordmark.swift")
        process.arguments = [script.path, "--font", script.path]
        process.standardError = Pipe()
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 2)
    }

    @Test func noFontFileIsInTheTree() throws {
        let manager = FileManager.default
        let enumerator = try #require(manager.enumerator(at: Self.root, includingPropertiesForKeys: nil))
        var fonts: [String] = []
        for case let url as URL in enumerator {
            let name = url.lastPathComponent
            if name == ".build" || name == ".git" { enumerator.skipDescendants(); continue }
            if ["ttf", "otf", "woff", "woff2", "ttc"].contains(url.pathExtension.lowercased()) { fonts.append(url.path) }
        }
        #expect(fonts.isEmpty, "\(fonts)")
    }
}
