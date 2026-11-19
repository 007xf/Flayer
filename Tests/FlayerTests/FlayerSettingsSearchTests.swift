import Testing
@testable import Flayer

/// Searching settings for a feature reaches the pane that has it, including sections
/// added after the first settings release.
@Suite("Settings search")
struct FlayerSettingsSearchTests {
    @Test func featureWordsFindTheirPane() {
        let expected: [(String, FlayerSettingsPane)] = [
            ("屏蔽词", .live), ("弹幕 字号", .live), ("正则", .live), ("yt-dlp", .live),
            ("着色器链", .engine), ("Anime4K", .engine), ("glsl", .engine),
            ("画质预设", .engine), ("EDR", .video),
            ("无缝", .playback), ("倒计时", .playback), ("片头", .playback),
            ("屏幕边距", .video), ("3D", .video), ("宽高比", .video),
            ("频谱", .audio), ("3D 字幕", .subtitles), ("opensubtitles", .subtitles),
            ("简索", .library), ("术语表", .translation), ("录制", .capture), ("诊断", .advanced),
        ]
        for (query, pane) in expected {
            #expect(FlayerSettingsPane.matching(query).contains(pane), "\(query) → \(pane)")
        }
    }

    @Test func everyWordMustMatchAndEmptyShowsAll() {
        #expect(FlayerSettingsPane.matching("  ") == FlayerSettingsPane.allCases)
        #expect(FlayerSettingsPane.matching("弹幕 屏蔽词") == [.live])
        #expect(FlayerSettingsPane.matching("弹幕 不存在的词").isEmpty)
    }
}

/// 增强对比度 brightens dimmed text but keeps the three levels in order.
@Suite("Increased contrast text levels")
struct FlayerContrastTokenTests {
    @Test func dimTextBrightensAndKeepsItsOrder() {
        for increased in [false, true] {
            let levels = [FlayerPalette.TextLevel.secondary, .tertiary, .disabled].map { FlayerPalette.textOpacity($0, increasedContrast: increased) }
            #expect(levels == levels.sorted(by: >), "secondary > tertiary > disabled")
        }
        for level in [FlayerPalette.TextLevel.secondary, .tertiary, .disabled] {
            #expect(FlayerPalette.textOpacity(level, increasedContrast: true) > FlayerPalette.textOpacity(level, increasedContrast: false) + 0.13)
        }
        // The specification's exact increased-contrast levels (secondary rises 0.14, so a step of 0.15 can not hold).
        #expect([FlayerPalette.TextLevel.secondary, .tertiary, .disabled].map { FlayerPalette.textOpacity($0, increasedContrast: true) } == [0.86, 0.72, 0.50])
        #expect(FlayerPalette.textOpacity(.secondary, increasedContrast: false) == 0.72, "Over-video secondary text is 0.72 since the redesign (was 0.68)")
    }
}
