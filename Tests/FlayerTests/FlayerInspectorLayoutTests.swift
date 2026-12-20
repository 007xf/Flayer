import AppKit
import SwiftUI
import Testing
@testable import Flayer

/// The inspector and the playback-info card in every language (l10n lane "player-inspector"): nothing grows past the panel
/// (G4, P6), chips wrap instead of being cut (P5), label columns never cut a word (G1, P6, P7).
@Suite("Flayer inspector layout in every language", .serialized)
@MainActor struct FlayerInspectorLayoutTests {
    static let languages: [FlayerL10n.Language] = [.ru, .de, .es, .fr, .ptBR, .ja, .ko, .en, .zhHant, .zhHans]

    private func withFixture(_ body: (FlayerRenderFixture, FlayerPreferencesStore) throws -> Void) throws {
        _ = NSApplication.shared
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-inspector-layout-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let preferences = FlayerPreferencesStore(fileURL: work.appendingPathComponent("preferences.json"))
        try FlayerPreferencesStore.$scopedStore.withValue(preferences) {
            let fixture = try FlayerRenderFixture(work: work)
            defer { fixture.library.close() }
            try body(fixture, preferences)
        }
    }

    /// The size a tab asks for when it is offered `width`: a row that cannot shrink makes it larger than the offer.
    private func demandedWidth<V: View>(_ view: V, offered width: CGFloat) -> CGFloat {
        let controller = NSHostingController(rootView: view)
        return controller.sizeThatFits(in: CGSize(width: width, height: 20_000)).width
    }

    private func tab<V: View>(_ content: V) -> some View {
        VStack(alignment: .leading, spacing: FlayerSpace.xxs) { content }
    }

    @Test func everyInfoFixtureUsesAnInventedSourceOutsideTheHomeAndWorkFolders() throws {
        try withFixture { fixture, _ in
            let surfaces = FlayerRenderSurfaces.inspector.filter { $0.name.hasPrefix("inspector-info") }
            #expect(Set(surfaces.map(\.name)) == ["inspector-info", "inspector-info-no-audio"])
            for surface in surfaces {
                let env = FlayerRenderEnv(fixture: fixture, options: FlayerRenderOptions(), appearance: .light, frame: nil, size: surface.size)
                let built = try surface.build(env)
                built.view.layoutSubtreeIfNeeded()
                let session = fixture.session
                #expect(session.ui.inspectorVisible && session.ui.inspectorTab == .info)
                let media = try #require(session.model.media)
                let source = try #require(media.sourceURL)
                let invented = source.isFileURL && source.path == "/Volumes/Media/Alpine Trail 4K.mkv"
                let containsPrivatePath = source.path.contains(NSHomeDirectory()) || source.path.contains(fixture.work.path)
                #expect(invented, "\(surface.name) must show the invented media path")
                #expect(!containsPrivatePath, "\(surface.name) leaked the home or renderer work directory")
                #expect((media.audioCodec == nil) == (surface.name == "inspector-info-no-audio"))
                #expect(!session.hasVodLoaded && !session.hasCinemaLoaded)
                #expect(session.offlineIfLoaded == nil)
            }

            let properties = try #require(FlayerRenderSurfaces.main.first { $0.name == "overlay-properties" })
            let env = FlayerRenderEnv(fixture: fixture, options: FlayerRenderOptions(), appearance: .light, frame: nil, size: .init(width: 1080, height: 720))
            let built = try properties.build(env)
            built.view.layoutSubtreeIfNeeded()
            guard case .properties(let file) = fixture.session.ui.overlay else {
                Issue.record("The properties fixture must present the properties sheet")
                return
            }
            let location = FilePropertiesView.location(for: file, snapshot: env.snapshotContext())
            let invented = location == "/Volumes/Media"
            let containsPrivatePath = location.contains(NSHomeDirectory()) || location.contains(fixture.work.path)
            let readsOriginalFile = file == fixture.playingFile
            let ordinaryLocationUnchanged = FilePropertiesView.location(for: file, snapshot: nil) == file.deletingLastPathComponent().path
            #expect(invented, "overlay-properties must show the invented media folder")
            #expect(!containsPrivatePath, "overlay-properties leaked the home or renderer work directory")
            #expect(readsOriginalFile && ordinaryLocationUnchanged)
            #expect(!fixture.session.hasVodLoaded && !fixture.session.hasCinemaLoaded && fixture.session.offlineIfLoaded == nil)
            fixture.reset()
            #expect(env.snapshotContext().propertiesFolder == nil)
        }
    }

    @Test func quickSearchUsesDisplayFoldersOnlyUntilTheNextFixtureReset() throws {
        try withFixture { fixture, _ in
            let original = fixture.playingFile
            let database = try #require(fixture.library.database)
            try database.run("""
                INSERT INTO media (path, title, kind, container, duration, date_added, last_played)
                VALUES (?, 'Alpine Trail', 'file', 'mkv', 2650, 1, 1)
                """, [.text(original.standardizedFileURL.path)])
            let overlays = FlayerRenderSurfaces.main.filter {
                $0.name == "overlay-quick-search-files" || $0.name == "overlay-quick-search-playing"
            }
            #expect(overlays.count == 2)
            for surface in overlays {
                let env = FlayerRenderEnv(fixture: fixture, options: FlayerRenderOptions(), appearance: .light, frame: nil, size: .init(width: 1080, height: 720))
                _ = try surface.build(env)
                if surface.name == "overlay-quick-search-files" {
                    let item = try #require(fixture.library.recent().first)
                    #expect(item.url == FlayerRenderPath.overlayFile(original))
                    #expect(item.duration == 2650)
                } else {
                    let expected = fixture.recentFiles.map { FlayerRenderPath.overlayFile($0) }
                    #expect(fixture.playlist.items.map(\.url) == expected)
                }
                fixture.reset()
                let restored = fixture.library.item(for: original)?.duration == 2650
                #expect(restored)
                #expect(FileManager.default.fileExists(atPath: original.path))
                if surface.name == "overlay-quick-search-playing" {
                    let restoredQueue = fixture.playlist.items.map(\.url) == fixture.recentFiles
                    #expect(restoredQueue)
                }
            }
        }
    }

    // MARK: Nothing wider than the panel

    @Test func noInspectorTabAsksForMoreThanThePanelHas() throws {
        try withFixture { fixture, preferences in
            fixture.apply(.playing)
            let session = fixture.session
            let width = InspectorFit.contentWidth(textScale: 1)
            for language in Self.languages {
                FlayerL10n.$override.withValue(language) {
                    for mode in PictureEffectMode.allCases {
                        preferences.value.pictureEffects.mode = mode
                        let tabs: [(String, AnyView)] = [
                            ("subtitles", AnyView(tab(SubtitleTab(session: session)))),
                            ("chapters", AnyView(tab(ChaptersTab(session: session)))),
                            ("audio", AnyView(tab(AudioTab(session: session)))),
                            ("video/\(mode.rawValue)", AnyView(tab(VideoTab(session: session)))),
                            ("info", AnyView(tab(InfoTab(session: session)))),
                        ]
                        for (name, view) in tabs {
                            let demanded = demandedWidth(view, offered: width)
                            #expect(demanded <= width + 0.5, "\(language) \(name) asks for \(demanded) pt in a \(width) pt panel")
                        }
                    }
                }
            }
        }
    }

    @Test func theVideoTabKeepsItsWidthInTheWidestInterfaceTextSize() throws {
        try withFixture { fixture, preferences in
            fixture.apply(.playing)
            let session = fixture.session
            let scale: CGFloat = 1.25
            let width = InspectorFit.contentWidth(textScale: scale)
            for language in Self.languages {
                FlayerL10n.$override.withValue(language) {
                    preferences.value.pictureEffects.mode = .anime
                    let view = tab(VideoTab(session: session)).environment(\.flayerTextScale, scale)
                    let demanded = demandedWidth(view, offered: width)
                    #expect(demanded <= width + 0.5, "\(language) video tab at 125 % asks for \(demanded) pt in \(width) pt")
                }
            }
        }
    }

    // MARK: Chips (P5)

    @Test func everyChipFitsTheRowOnItsOwnSoTheFlowNeverCutsOne() {
        let width = InspectorFit.contentWidth(textScale: 1)
        let font = FlayerFit.nsFont(.cardCaption, emphasized: true)
        let symbol = FlayerMetrics.capsuleGlyph + FlayerMetrics.capsuleGap
        for language in Self.languages {
            FlayerL10n.$override.withValue(language) {
                let titles = [FL("加载字幕"), FL("翻译字幕"), FL("在线字幕"), FL("AI 识别"), FL("浏览"), FL("弹弹play 匹配…"), FL("更换弹幕…"),
                              FL("本地弹幕文件…"), FL("加载外部音轨"), "A  " + FL("未设置"), "B  " + FL("未设置")]
                for title in titles {
                    let chip = FlayerFit.textWidth(title, font: font) + symbol + FlayerMetrics.chipPadding * 2
                    #expect(chip <= width, "\(language): chip \"\(title)\" needs \(chip) pt, the row has \(width)")
                }
            }
        }
    }

    @Test func chipRowsWrapInsteadOfSqueezing() {
        // Russian: the second subtitle row (online, AI, browse) does not fit in one line, so the flow starts another row.
        let width = InspectorFit.contentWidth(textScale: 1)
        let font = FlayerFit.nsFont(.cardCaption, emphasized: true)
        let symbol = FlayerMetrics.capsuleGlyph + FlayerMetrics.capsuleGap
        func widths(_ titles: [String]) -> [CGFloat] { titles.map { FlayerFit.textWidth($0, font: font) + symbol + FlayerMetrics.chipPadding * 2 } }
        let russian = FlayerL10n.$override.withValue(.ru) { widths([FL("在线字幕"), FL("AI 识别"), FL("浏览")]) }
        #expect(FlayerFlowLayout.breakLines(widths: russian, available: width, spacing: FlayerSpace.sm).count >= 2)
        let chinese = FlayerL10n.$override.withValue(.zhHans) { widths([FL("在线字幕"), FL("AI 识别"), FL("浏览")]) }
        #expect(FlayerFlowLayout.breakLines(widths: chinese, available: width, spacing: FlayerSpace.sm).count == 1,
                "Simplified Chinese keeps its single row")
    }

    // MARK: Label columns (G1, P6, P7)

    @Test func theInfoLabelColumnNeverCutsAWordAndKeepsTheChineseWidth() {
        let width = InspectorFit.contentWidth(textScale: 1)
        for language in Self.languages {
            FlayerL10n.$override.withValue(language) {
                let labels = [FL("标题"), FL("来源"), FL("容器"), FL("时长"), FL("编码"), FL("分辨率"), FL("帧率"), FL("位深"), "HDR", FL("硬件解码"),
                              FL("渲染"), FL("声道"), FL("采样率"), FL("掉帧"), FL("显示帧率"), FL("音画同步"), FL("视频码率"), FL("音频码率"), FL("缓存")]
                let column = InspectorFit.labelColumn(labels: labels, style: .callout, scale: 1, containerWidth: width,
                                                      minimum: FlayerMetrics.inspectorInfoLabelWidth)
                let font = FlayerFit.nsFont(.callout)
                let widestWord = labels.map { FlayerFit.widestUnbreakable(in: $0, font: font) }.max() ?? 0
                #expect(column >= widestWord, "\(language): column \(column) is narrower than its widest word \(widestWord)")
                #expect(column <= max(width * InspectorFit.labelShare + 2, widestWord + 2) + 1, "\(language): column \(column) is wider than its share")
                #expect(column >= FlayerMetrics.inspectorInfoLabelWidth)
                if language == .zhHans { #expect(column == FlayerMetrics.inspectorInfoLabelWidth) }
            }
        }
    }

    @Test func thePlaybackInfoLabelColumnNeverCutsAWordAndKeepsTheChineseWidth() {
        let width = PlaybackInfoHUD.maximumWidth - FlayerSpace.md * 2
        for language in Self.languages {
            FlayerL10n.$override.withValue(language) {
                let labels = [FL("内核"), FL("视频"), FL("音频"), FL("码率"), FL("显示", context: "display"), FL("同步"), FL("缓存"), FL("位置", context: "playback")]
                let column = InspectorFit.labelColumn(labels: labels, style: .caption, scale: 1, containerWidth: width, minimum: FlayerSpace.xxl)
                let font = FlayerFit.nsFont(.caption)
                for label in labels {
                    #expect(FlayerFit.widestUnbreakable(in: label, font: font) <= column, "\(language): \"\(label)\" is cut in a \(column) pt column")
                }
                if language == .zhHans { #expect(column == FlayerSpace.xxl) }
                // At most two lines for any label.
                #expect(labels.allSatisfy { FlayerFit.lineCount($0, font: font, width: column) <= 2 }, "\(language)")
            }
        }
    }

    @Test func thePlaybackInfoCardStaysInsideItsWidthInEveryLanguage() throws {
        try withFixture { fixture, _ in
            fixture.apply(.playing)
            for language in Self.languages {
                FlayerL10n.$override.withValue(language) {
                    let controller = NSHostingController(rootView: PlaybackInfoHUD(session: fixture.session))
                    let size = controller.sizeThatFits(in: CGSize(width: PlaybackInfoHUD.maximumWidth, height: 20_000))
                    #expect(size.width <= PlaybackInfoHUD.maximumWidth + 0.5, "\(language): card asks for \(size.width)")
                    if language == .zhHans { #expect(abs(size.width - FlayerMetrics.hudWidth) < 0.5, "Simplified Chinese keeps 340 pt") }
                }
            }
        }
    }

    @Test func theCardGrowsOnlyWhenTheLabelColumnTakesTheValuesRoom() {
        #expect(PlaybackInfoHUD.cardWidth(labelColumn: FlayerSpace.xxl) == FlayerMetrics.hudWidth)
        #expect(PlaybackInfoHUD.cardWidth(labelColumn: 40) > FlayerMetrics.hudWidth)
        #expect(PlaybackInfoHUD.cardWidth(labelColumn: 100) > FlayerMetrics.hudWidth)
        #expect(PlaybackInfoHUD.cardWidth(labelColumn: 400) == PlaybackInfoHUD.maximumWidth)
    }

    // MARK: Engine picker (G3)

    @Test func theEnginePickerBecomesAMenuWhenItsSegmentsDoNotFit() {
        let width = InspectorFit.contentWidth(textScale: 1)
        func fits(_ language: FlayerL10n.Language) -> Bool {
            FlayerL10n.$override.withValue(language) {
                FlayerFit.segmentsFit(titles: [FL("mpv（推荐）"), FL("系统 AVFoundation")], available: width)
            }
        }
        #expect(fits(.zhHans), "Simplified Chinese keeps the segmented control")
        #expect(!fits(.fr) || !fits(.ru) || !fits(.es), "at least one longer language switches to the menu")
    }

    // MARK: Text

    @Test func theKoreanLatencyUsesTheKoreanSecondLikeTheOtherDurations() {
        FlayerL10n.$override.withValue(.ko) {
            #expect(FL("延迟 %.1fs").hasSuffix("초"))
            #expect(FlayerL10n.decimal(FL("延迟 %.1fs"), 2.4).hasSuffix("2.4초"))
        }
    }
}
