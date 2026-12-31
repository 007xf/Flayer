import AppKit
import Foundation
import Testing
@testable import Flayer

/// The surface names each group of 0.7.0 interface surfaces must register; a task fills in its own group's array in its own
/// `FlayerRenderExpected+<group>.swift`.
enum FlayerRenderExpected {
    static var all: [String] {
        shell + shellHome + vodSettings + vodFollow + vodDetail070 + vodPlayer + vodInspector + cinema + libraryTools + localTools + keys + keysPolish1 + vodSources + vodPage + settings073
    }
}

@Suite("Offscreen interface snapshots", .serialized)
@MainActor struct FlayerRenderUITests {
    private var names: [String] { FlayerRenderSurfaces.all.map(\.name) }

    @Test func listContainsTheExpectedSurfacesAndNamesAreUnique() {
        let expected = ["design-shared-073", "design-room", "design-tiles", "live-page", "live-page-700", "live-page-old-records", "detail-poster-hover", "detail-poster-focus", "detail-missing-playback-file", "detail-poster-menus", "dialog-match-season", "dialog-match-season-de", "dialog-match-season-matching-off", "detail-poster-hover-dark-poster", "detail-poster-hover-compact", "detail-poster-focus-compact", "detail-series-split-related", "detail-split-unit-page", "home-tile-menu", "detail-back-long-760", "detail-back-long-640", "drives-overlay-detail-long", "detail-back-long-de-760", "detail-back-long-scrolled", "detail-back-long-wide-1180", "detail-back-long-wide-edge", "detail-back-long-wide-scrolled", "settings-input-builtin-off-720", "settings-input-builtin-off-de-720", "settings-input-builtin-off-ru-720", "vod-charts-tmdb-consent", "vod-room-charts-700", "vod-room-charts-1180", "vod-room-charts-1600", "vod-room-loading-1180", "vod-room-wall-1180", "vod-room-browse-700", "vod-room-browse-1180", "vod-room-browse-1600", "vod-room-follow-700", "vod-room-follow-1180", "vod-room-follow-1600", "vod-room-results-700", "vod-room-results-1180", "vod-room-results-1600", "vod-room-sources-1180", "vod-room-error-1180", "vod-results-grid", "vod-results-partial-failure", "vod-results-narrow-640", "vod-searching", "vod-empty-first", "vod-empty-no-sources", "vod-empty-no-results", "vod-empty-all-failed", "vod-detail-series", "vod-detail-series-120", "vod-detail-film", "vod-detail-probing", "vod-detail-unavailable", "vod-detail-narrow-640", "vod-detail-narrow-520", "vod-sources-panel", "vod-sources-panel-empty", "settings-vod", "settings-vod-full", "player-vod-line-menu", "home-first-launch", "home-first-launch-online-notice", "home-many", "home-few", "home-drag-over", "home-narrow-700", "home-narrow-520", "home-scrolled", "home-recents-page", "home-recents-mixed", "home-recents-long-name", "home-narrow-640-recents", "match-dialog-results", "detail-series", "detail-series-60", "detail-series-sources", "player-chrome", "player-fullscreen", "player-long-title", "player-volume-bar", "player-paused", "player-live", "player-error", "player-error-drive-file", "player-error-drive-retrying", "detail-error-drive-file", "settings-translation-openai-keychain-denied", "player-ended", "player-ended-single", "player-ended-countdown", "player-scrub-hover-picture", "player-scrub-hover-time", "player-narrow-scrub-hover-picture", "player-mini-scrub-hover-picture", "player-scrub-hover-edge-start", "player-scrub-hover-edge-end", "player-scrub-preview-network-time-only", "player-scrub-preview-network-cached", "settings-online-posters-tmdb-builtin-field", "osd-message", "osd-volume",
                        "player-live-no-speed-wide", "player-live-no-speed-compact", "player-audio-only-long-title",
                        "inspector-audio-loudness-low", "inspector-audio-loudness-high", "overlay-palette", "overlay-quick-search-files", "overlay-translate", "inspector-playlist", "inspector-video-effects-smart",
                        "inspector-video-effects-custom", "dialog-text", "dialog-shader-chain-levels", "settings-general", "settings-network", "settings-network-cache-empty", "settings-network-cache-off", "settings-network-cache-full", "settings-network-drive-frames", "settings-advanced",
                        "panel-online-subtitles", "live-browser-start", "drives-media-server",
                        "drives-quarkfs-legacy-available", "drives-quarkfs-not-running", "drives-quarkfs-webdav-stopped",
                        "drives-quarkfs-port-taken", "drives-quarkfs-needs-setup", "drives-quarkfs-not-installed",
                        "drives-mounted-fuse-volume", "drives-root", "drives-root-two", "drives-root-narrow-640", "drives-root-online-notice", "drives-root-starting", "drives-root-quarkfs-not-running", "drives-root-empty",
                        "drives-add-webdav", "drives-add-server", "drives-add-share", "drives-folder-loading", "drives-folder-slow",
                        "drives-folder-empty", "drives-folder-filter-none", "drives-folder-disconnected", "drives-folder-metered",
                        "drives-folder-history-off", "drives-folder-pictures-loading", "drives-overlay-folder", "drives-overlay-folder-online-notice", "drives-overlay-root",
                        "drives-folder-grid", "drives-folder-online-notice", "drives-folder-online-notice-narrow-640", "drives-folder-list",
                        "drives-folder-folders-grid", "drives-folder-folders-list", "drives-folder-seasons", "drives-folder-seasons-list", "drives-folder-folders-grid-narrow-640", "drives-folder-folders-list-narrow-640",
                        "drives-folder-folders-largest-520", "drives-folder-deep-path-700", "drives-folder-list-largest-520", "drives-folder-selection-list", "drives-folder-focus-grid", "drives-folder-no-data", "drives-folder-no-data-list", "drives-folder-generated", "drives-folder-read-failures", "drives-folder-bracketed", "drives-folder-numbered",
                        "drives-folder-selection", "drives-folder-selection-narrow-640", "drives-folder-error", "drives-folder-long-names", "drives-folder-long-names-list", "drives-folder-narrow-640",
                        "drives-folder-narrow-640-list", "drives-detail-series", "drives-detail-series-scrolled", "drives-detail-series-cast",
                        "drives-detail-film", "drives-detail-film-info", "drives-detail-unmatched", "drives-detail-no-data", "drives-detail-online-notice",
                        "drives-detail-history-off", "drives-detail-error", "drives-detail-narrow-640", "drives-overlay-detail",
                        "handoff-confirm-magnet", "handoff-confirm-torrent", "handoff-confirm-share", "handoff-confirm-cloud-mode", "handoff-confirm-cloud-direct", "handoff-confirm-torrent-cloud", "handoff-confirm-batch", "handoff-no-app", "handoff-no-app-torrent", "handoff-no-app-share",
                        "home-download-notice", "home-download-notice-multi", "settings-handoff", "settings-handoff-no-folder",
                        "drives-folder-many", "drives-folder-many-list", "drives-folder-contrast", "drives-folder-context-menu", "drives-folder-options-menu",
                        "settings-accounts", "settings-accounts-signed-in", "settings-accounts-on", "accounts-browser-notice", "login-window",
                        "login-window-blocked", "login-window-google",
                        "menubar-glyph", "menubar-menu-standin-idle", "menubar-menu-standin-video", "menubar-menu-standin-live", "menubar-menu-standin-history-off",
                        "panel-transcription-short", "panel-transcription-running-short",
                        "panel-transcription-drive-preparing-short", "panel-transcription-drive-connecting-short",
                        "panel-transcription-drive-analysing-short", "panel-transcription-drive-running-short",
                        "panel-transcription-drive-over-limit-short", "panel-transcription-drive-cancelling-short",
                        "panel-transcription-translate-running-short", "panel-transcription-translate-finished-short",
                        "panel-transcription-translate-failed-short", "panel-transcription-translate-failed-narrow-short",
                        "panel-transcription-translate-failed-stored", "panel-transcription-translate-failed-stored-short",
                        "panel-transcription-finished-summary-short", "panel-transcription-finished-vad-off-short",
                        "panel-transcription-finished-warning-short", "panel-transcription-error-short",
                        "panel-transcription-loading-short", "panel-transcription-live-refused-short",
                        "panel-transcription-same-language-short", "panel-transcription-web-stored-short",
                        "panel-transcription-running-settings-expanded", "panel-transcription-drive-over-limit-min",
                        "panel-transcription-translate-failed-narrow-min", "panel-transcription-finished-summary-large-text-short",
                        "panel-transcription-drive-over-limit-large-text-min"]
        for name in expected + FlayerRenderExpected.all { #expect(names.contains(name), "missing surface \(name)") }
        #expect(Set(names).count == names.count)
        for pane in FlayerSettingsPane.allCases { #expect(names.contains("settings-" + pane.rawValue)) }
        for mode in PictureEffectMode.allCases { #expect(names.contains("inspector-video-effects-" + mode.rawValue)) }
    }

    @Test func parsingAcceptsGoodInputAndExpandsGroups() throws {
        let options = try FlayerRenderOptions.parse(["--render-ui", "--out", "/tmp/x", "--surface", "settings-*", "--surface", "home-first-launch", "--appearance", "dark",
                                                      "--size", "800x500", "--reduce-motion", "--increase-contrast"], knownSurfaces: names)
        #expect(options.appearances == [.dark] && options.size == CGSize(width: 800, height: 500))
        #expect(options.reduceMotion && options.increaseContrast && !options.reduceTransparency)
        let chosen = options.selectedNames(from: names)
        #expect(chosen.contains("home-first-launch") && chosen.contains("settings-general") && !chosen.contains("player-chrome"))
        #expect(try FlayerRenderOptions.parse(["--render-ui", "--list"], knownSurfaces: names).list)
        #expect(!options.legacyMaterials)
        #expect(try FlayerRenderOptions.parse(["--render-ui", "--out", "/tmp/x", "--legacy-materials"], knownSurfaces: names).legacyMaterials)
    }

    @Test func parsingRejectsBadInput() {
        let bad: [[String]] = [
            ["--render-ui"],                                                    // no --out
            ["--render-ui", "--out"],                                           // missing value
            ["--render-ui", "--out", "/tmp/x", "--surface", "no-such-surface"],
            ["--render-ui", "--out", "/tmp/x", "--appearance", "sepia"],
            ["--render-ui", "--out", "/tmp/x", "--size", "800"],
            ["--render-ui", "--out", "/tmp/x", "--size", "10x10"],
            ["--render-ui", "--out", "/tmp/x", "--bogus"],
        ]
        for arguments in bad {
            #expect(throws: FlayerRenderOptions.ParseError.self, "\(arguments)") { try FlayerRenderOptions.parse(arguments, knownSurfaces: names) }
        }
    }

    /// Gated: it builds a session and hosts real views (FLAYER_RENDER_UI_TEST=1). Run in a filtered test process.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FLAYER_RENDER_UI_TEST"] == "1"))
    func rendersTwoSurfacesInBothAppearances() throws {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-render-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: out) }
        let status = FlayerRenderUI.run(arguments: ["--render-ui", "--out", out.path, "--surface", "settings-general", "--surface", "home-first-launch", "--surface", "home-scrolled"])
        #expect(status == 0)
        func pixels(_ name: String) throws -> NSBitmapImageRep {
            let data = try Data(contentsOf: out.appendingPathComponent(name + ".png"))
            return try #require(NSBitmapImageRep(data: data))
        }
        func distinctColours(_ rep: NSBitmapImageRep) -> Int {
            var seen = Set<UInt32>()
            for y in stride(from: 0, to: rep.pixelsHigh, by: 7) {
                for x in stride(from: 0, to: rep.pixelsWide, by: 7) {
                    guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    seen.insert(UInt32(c.redComponent * 255) << 16 | UInt32(c.greenComponent * 255) << 8 | UInt32(c.blueComponent * 255))
                }
            }
            return seen.count
        }
        for name in ["settings-general--light", "settings-general--dark", "home-first-launch--light", "home-first-launch--dark"] {
            let rep = try pixels(name)
            #expect(distinctColours(rep) > 1, "\(name) is blank")
        }
        let home = try pixels("home-first-launch--light")
        #expect(home.pixelsWide == 2360 && home.pixelsHigh == 1440, "home is 1180x720 at 2x")
        let settings = try pixels("settings-general--light")
        #expect(settings.pixelsWide == 1720 && settings.pixelsHigh == 1240, "settings is 860x620 at 2x")
        // Scrolled home: the top row (52 pt, 104 px) ends in a hairline once the content has scrolled under it, so a pixel column in the
        // gap between two tiles steps down at the row's bottom edge (without the flag raised there is no step at all).
        let scrolled = try pixels("home-scrolled--light")
        func red(_ y: Int) -> CGFloat { scrolled.colorAt(x: 767, y: y)?.usingColorSpace(.sRGB)?.redComponent ?? -1 }
        #expect(red(98) - red(102) > 0.04, "a hairline closes the top row: rows 98 and 102 read \(red(98)) and \(red(102))")
        // Settings follow the system appearance: the two pictures differ.
        let light = try pixels("settings-general--light"), dark = try pixels("settings-general--dark")
        let a = light.colorAt(x: 1200, y: 700)?.usingColorSpace(.sRGB), b = dark.colorAt(x: 1200, y: 700)?.usingColorSpace(.sRGB)
        #expect(a != nil && b != nil && abs(a!.redComponent - b!.redComponent) > 0.2, "light and dark settings differ")
        // The home screen follows the system appearance (it was dark-locked before the redesign): the window does not lock it.
        let sidecar = try JSONSerialization.jsonObject(with: Data(contentsOf: out.appendingPathComponent("home-first-launch--light.json"))) as? [String: Any]
        #expect(sidecar?["surface"] as? String == "home-first-launch")
        #expect(sidecar?["appearanceLockedByTheWindow"] as? Bool == false)
        let homeDark = try pixels("home-first-launch--dark")
        let h1 = home.colorAt(x: 1200, y: 1300)?.usingColorSpace(.sRGB), h2 = homeDark.colorAt(x: 1200, y: 1300)?.usingColorSpace(.sRGB)
        #expect(h1 != nil && h2 != nil && abs(h1!.redComponent - h2!.redComponent) > 0.2, "light and dark home differ")
        // The snapshot stacks an opaque black stand-in for the video view under the interface, as the real window does:
        // a home screen that paints no surface of its own would come out black here. Light is light, dark is not black.
        #expect(h1.map { $0.redComponent > 0.8 && $0.greenComponent > 0.8 } == true, "the home content area is painted light, not left to the black video view")
        #expect(h2.map { $0.redComponent > 0.02 } == true, "the dark home content area is the dark surface, not black")
    }

    /// Gated like the test above (own process). The back-pill and key-settings surfaces of 0.7.0 task K really render: no failure inside
    /// their build closures, every picture is written, and the German and Russian ones differ from the source-language settings picture.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FLAYER_RENDER_UI_TEST"] == "1"))
    func theBackPillAndKeySettingsSurfacesRender() throws {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-render-k-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: out) }
        let surfaces = ["detail-back-long-760", "detail-back-long-640", "detail-back-long-de-760", "detail-back-long-scrolled", "detail-back-long-wide-1180",
                        "detail-back-long-wide-edge", "detail-back-long-wide-scrolled", "settings-input-builtin-off-720", "settings-input-builtin-off-de-720",
                        "settings-input-builtin-off-ru-720"]
        var arguments = ["--render-ui", "--out", out.path, "--appearance", "light"]
        for name in surfaces + ["drives-overlay-detail-long"] { arguments += ["--surface", name] }
        #expect(FlayerRenderUI.run(arguments: arguments) == 0)
        for name in surfaces {
            let data = try Data(contentsOf: out.appendingPathComponent(name + "--light.png"))
            #expect(NSBitmapImageRep(data: data) != nil, "\(name) is a picture")
        }
        let overlay = try FileManager.default.contentsOfDirectory(atPath: out.path).filter { $0.hasPrefix("drives-overlay-detail-long--") && $0.hasSuffix(".png") }
        #expect(overlay.count == 2, "both video frames")
        let source = try Data(contentsOf: out.appendingPathComponent("settings-input-builtin-off-720--light.png"))
        for name in ["settings-input-builtin-off-de-720", "settings-input-builtin-off-ru-720"] {
            #expect(try Data(contentsOf: out.appendingPathComponent(name + "--light.png")) != source, "\(name) is not the source-language picture")
        }
    }

    /// Gated like the test above (own process). A surface rendered with --language de gets the code in its name and its JSON and
    /// differs from the same surface rendered in the source language.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FLAYER_RENDER_UI_TEST"] == "1"))
    func aSurfaceRenderedInGermanDiffersFromTheSourceLanguageAndCarriesTheCode() throws {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-render-de-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: out) }
        #expect(FlayerRenderUI.run(arguments: ["--render-ui", "--out", out.path, "--surface", "settings-general", "--appearance", "dark"]) == 0)
        #expect(FlayerRenderUI.run(arguments: ["--render-ui", "--out", out.path, "--surface", "settings-general", "--appearance", "dark", "--language", "de"]) == 0)
        let plain = try Data(contentsOf: out.appendingPathComponent("settings-general--dark.png"))
        let german = try Data(contentsOf: out.appendingPathComponent("settings-general--dark--de.png"))
        #expect(!plain.isEmpty && !german.isEmpty && plain != german, "the German picture is not the source-language picture")
        let sidecar = try JSONSerialization.jsonObject(with: Data(contentsOf: out.appendingPathComponent("settings-general--dark--de.json"))) as? [String: Any]
        #expect(sidecar?["language"] as? String == "de" && sidecar?["file"] as? String == "settings-general--dark--de.png")
        let source = try JSONSerialization.jsonObject(with: Data(contentsOf: out.appendingPathComponent("settings-general--dark.json"))) as? [String: Any]
        #expect(source?["language"] is NSNull, "no language recorded without the flag")
        #expect(FlayerL10n.override == nil, "the task-local language does not leak out of the run")
    }

    /// Gated like the test above (own process). A surface that switches an interface option on makes the app save it; in snapshot
    /// mode that save stays in the injected `FlayerInMemoryDefaults` store, so no persistent domain or plist file is ever created
    /// in the real `~/Library/Preferences`.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FLAYER_RENDER_UI_TEST"] == "1"))
    func aRenderRunLeavesNoPreferencesDomainBehind() throws {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-render-prefs-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: out) }
        let root = try FlayerUITestEnvironment.validatedRoot(in: out.appendingPathComponent(".render-work", isDirectory: true))
        let suite = try FlayerUITestEnvironment.$renderRoot.withValue(root) {
            try #require(FlayerUITestEnvironment.suiteName, "the run has an isolated data root")
        }
        #expect(suite.hasPrefix("flayer.system.tests.ui."))
        let preferencesDir = FlayerIsolatedDefaults.preferencesDirectory
        let file = preferencesDir.appendingPathComponent(suite + ".plist")
        #expect(UserDefaults.standard.persistentDomain(forName: suite) == nil, "no preferences domain exists before the run")
        #expect(!FileManager.default.fileExists(atPath: file.path), "no preferences file exists before the run")
        let matchingBefore = (try? FileManager.default.contentsOfDirectory(atPath: preferencesDir.path))?.filter { $0.hasPrefix(suite) } ?? []
        #expect(matchingBefore.isEmpty, "the real preferences directory has no files for the run's suite before the run")
        defer {
            let hasDomain = UserDefaults.standard.persistentDomain(forName: suite) != nil
            let hasFile = FileManager.default.fileExists(atPath: file.path)
            if hasDomain || hasFile { FlayerIsolatedDefaults.removeDomain(suite) }
        }
        #expect(FlayerRenderUI.run(arguments: ["--render-ui", "--out", out.path, "--surface", "hud-playback-info", "--appearance", "dark"]) == 0)
        #expect(FlayerUITestEnvironment.activeInMemoryDefaults == nil, "the in-memory defaults override ends with the run")
        let remaining = UserDefaults.standard.persistentDomain(forName: suite)
        #expect(remaining?["flayer.ui.options.v1"] == nil, "the interface options saved by the run never hit a persistent domain")
        #expect(remaining == nil, "no persistent preferences domain is created for the run's suite")
        #expect(!FileManager.default.fileExists(atPath: file.path), "no preferences file is created for the run's suite")
        let matchingAfter = (try? FileManager.default.contentsOfDirectory(atPath: preferencesDir.path))?.filter { $0.hasPrefix(suite) } ?? []
        #expect(matchingAfter.isEmpty, "the real preferences directory has no files for the run's suite after the run")
    }

    @Test func fixtureResetClearsEveryLeakedSessionHomeAndSharedSnapshotField() throws {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-fixture-reset-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let root = try FlayerUITestEnvironment.prepareRoot(in: work)
        let suite = FlayerUITestEnvironment.suiteName(for: root)
        let file = FlayerIsolatedDefaults.preferencesDirectory.appendingPathComponent(suite + ".plist")
        let inMemory = FlayerInMemoryDefaults()
        try FlayerUITestEnvironment.$renderRoot.withValue(root) {
            try FlayerUITestEnvironment.$renderDefaults.withValue(inMemory) {
                let preferences = FlayerPreferencesStore(fileURL: FlayerPreferencesStore.fileURL)
                try FlayerPreferencesStore.$scopedStore.withValue(preferences) {
                    let fixture = try FlayerRenderFixture(work: work)
                    defer { fixture.library.close() }
                    let homeFixture = try fixture.homeFixture()
                    defer { homeFixture.library.close() }

                    // Dirty the main session, home session, and process-wide snapshot hooks.
                    let trackID = FlayerTrackID(kind: .subtitle, raw: "2")
                    let record = AIResultRecord.transcript(language: "ja", engine: .whisper, modelName: "small-q5_1", identity: nil, now: Date(timeIntervalSinceReferenceDate: 784_000_000))
                    fixture.session.model.engine = .avfoundation
                    fixture.session.model.subtitleStyle.fontSize = 64
                    fixture.session.ui.holdIndicator = FlayerHoldIndicator(direction: .backward, rate: 2)
                    fixture.session.ui.snapshotAIResults = [trackID: AISubtitleTrackResult(record: record, fileName: "ai.ja.srt", fromCache: false, canDelete: true)]
                    fixture.session.ui.snapshotSubtitleNotice = "delete failed"
                    fixture.session.ui.appleTranslationMessage = "translating"
                    fixture.session.ui.routePickerOpen = true
                    fixture.session.ui.routePickerRevealed = true
                    fixture.session.ui.homeScrollOffsets[.home] = 240
                    fixture.session.ui.navigation.openTitle(key: "title-1")
                    fixture.session.ui.navigation.setSidebarHidden(true)
                    fixture.session.slots.set(7, for: FlayerSessionSlotKey<Int>("test.leak"))
                    fixture.session.cinemaPageKeys = { _ in true }
                    fixture.session.ui.vodPageMode = .follow
                    fixture.session.ui.vodBrowseSelection.year = 2024
                    fixture.session.ui.vodPlayback.titleKey = "leaked-title"
                    fixture.session.ui.showActionNotice(FlayerActionNoticeItem(symbol: "arrow.uturn.backward", text: "leaked", actionTitle: "undo", action: .openLinePanel,
                                                                               deadline: Date().addingTimeInterval(60), pausesOnHover: false))
                    fixture.session.ui.inspectorScrollTarget = .vodSkipPoints
                    fixture.session.ui.options.playbackInfoOverlay = true
                    fixture.session.ui.keyboardFocus.setKeyboardNavigating(true)
                    fixture.session.ui.keyboardFocus.simulateFocus(rank: 2)
                    _ = fixture.session.ui.keyboardFocus.claimRank()
                    fixture.session.controller.item.begin(generation: 99)
                    fixture.session.controller.item.known(title: "Leaked", kind: .driveFile)
                    fixture.session.controller.item.setStage(.ready)
                    fixture.session.controller.remoteCacheStatus.begin(generation: 99, totalLength: 1000, persistent: true)
                    fixture.session.controller.remoteCacheStatus.update(generation: 99, coveredRanges: [0..<500], progress: RemoteCacheProgress(bytesPresent: 500, totalLength: 1000, bytesPerSecond: 10))

                    homeFixture.session.ui.updateNotice = FlayerUpdateNotice(release: FlayerRenderSurfaces.fixtureRelease)
                    homeFixture.session.ui.pendingURLText = "https://live.bilibili.com/21452505"
                    homeFixture.session.ui.holdIndicator = FlayerHoldIndicator(direction: .forward, rate: 2)
                    homeFixture.session.home.posters.seed(FlayerRenderImages.poster(seed: 1), forKey: "seed-key")

                    OpenAICompatiblePreferences.snapshotSummary = "DeepSeek · deepseek-chat"
                    TranslateSheet.snapshotEngine.set(.openAICompatible)
                    AudioEffectInspectorSources.stand = AudioEffectFixtureSource(device: AudioEffectFixtureSource.airPods, content: .stereo)
                    FlayerPreferencesStore.shared.rememberLinkHost("media.example.invalid")

                    fixture.reset()

                    #expect(fixture.session.model.engine == .mpv)
                    #expect(fixture.session.model.subtitleStyle == FlayerSubtitleStyle())
                    #expect(fixture.session.ui.holdIndicator == nil)
                    #expect(fixture.session.ui.snapshotAIResults == nil)
                    #expect(fixture.session.ui.snapshotSubtitleNotice == nil)
                    #expect(fixture.session.ui.appleTranslation == nil)
                    #expect(fixture.session.ui.appleTranslationMessage == nil)
                    #expect(!fixture.session.ui.routePickerOpen && !fixture.session.ui.routePickerRevealed)
                    #expect(fixture.session.ui.homeScrollOffsets.isEmpty)
                    #expect(fixture.session.ui.navigation == HomeNavigation())
                    #expect(!fixture.session.ui.navigation.sidebarHidden)
                    #expect(fixture.session.slots.value(for: FlayerSessionSlotKey<Int>("test.leak")) == nil)
                    #expect(fixture.session.cinemaPageKeys == nil)
                    #expect(fixture.session.ui.vodPageMode == .search && fixture.session.ui.vodBrowseSelection == VodBrowseSelection())
                    #expect(fixture.session.ui.vodPlayback == FlayerVodPlaybackUIState())
                    #expect(fixture.session.ui.actionNotice == nil && fixture.session.ui.inspectorScrollTarget == nil)
                    #expect(fixture.session.ui.options == FlayerUIOptions())
                    #expect(FlayerUIOptions.load() == FlayerUIOptions())
                    #expect(inMemory.isEmpty)
                    #expect(!fixture.session.ui.keyboardFocus.isKeyboardNavigating)
                    #expect(fixture.session.ui.keyboardFocus.simulatedFocusRank == nil)
                    #expect(fixture.session.ui.keyboardFocus.claimRank() == 0)
                    #expect(fixture.session.controller.item.identity == nil && fixture.session.controller.item.stage == .none)
                    #expect(!fixture.session.controller.remoteCacheStatus.isActive && fixture.session.controller.remoteCacheStatus.coveredRanges.isEmpty)

                    #expect(homeFixture.session.ui.updateNotice == nil)
                    #expect(homeFixture.session.ui.pendingURLText.isEmpty)
                    #expect(homeFixture.session.ui.holdIndicator == nil)
                    let probeTitle = HomeFixtures.title("Probe.mkv")
                    var keyedTitle = probeTitle; keyedTitle.key = "seed-key"
                    #expect(homeFixture.session.home.posters.cachedUpdate(for: keyedTitle, pixelWidth: 324) == nil)

                    #expect(OpenAICompatiblePreferences.snapshotSummary == nil)
                    #expect(TranslateSheet.snapshotEngine.take() == nil)
                    #expect(AudioEffectInspectorSources.stand == nil)
                    #expect(FlayerPreferencesStore.shared.value.rememberedLinkHosts.isEmpty)
                }
            }
        }
        #expect(UserDefaults.standard.persistentDomain(forName: suite) == nil)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    /// Gated like the render tests above (own process). Rendering surfaces in either order (and rendering
    /// `inspector-subtitles` after `osd-hold-backward` and `inspector-subtitles-ai-delete-failed` versus alone)
    /// must yield byte-for-byte identical PNGs.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FLAYER_RENDER_UI_TEST"] == "1"))
    func renderingSurfacesInEitherOrderAndAfterLeakyNeighboursProducesIdenticalPNGs() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-render-order-" + UUID().uuidString, isDirectory: true)
        let dirAB = root.appendingPathComponent("ab", isDirectory: true)
        let dirBA = root.appendingPathComponent("ba", isDirectory: true)
        let dirAlone = root.appendingPathComponent("alone", isDirectory: true)
        let dirHomeAB = root.appendingPathComponent("home-ab", isDirectory: true)
        let dirHomeBA = root.appendingPathComponent("home-ba", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(FlayerRenderUI.run(arguments: ["--render-ui", "--out", dirAB.path,
                                               "--surface", "osd-hold-backward",
                                               "--surface", "inspector-subtitles-ai-delete-failed",
                                               "--surface", "inspector-subtitles",
                                               "--appearance", "dark"]) == 0)
        #expect(FlayerRenderUI.run(arguments: ["--render-ui", "--out", dirBA.path,
                                               "--surface", "inspector-subtitles",
                                               "--surface", "inspector-subtitles-ai-delete-failed",
                                               "--surface", "osd-hold-backward",
                                               "--appearance", "dark"]) == 0)
        #expect(FlayerRenderUI.run(arguments: ["--render-ui", "--out", dirAlone.path,
                                               "--surface", "inspector-subtitles",
                                               "--appearance", "dark"]) == 0)

        for name in ["osd-hold-backward--bright-frame--dark.png",
                     "osd-hold-backward--dark-frame--dark.png",
                     "inspector-subtitles-ai-delete-failed--bright-frame--dark.png",
                     "inspector-subtitles-ai-delete-failed--dark-frame--dark.png",
                     "inspector-subtitles--bright-frame--dark.png",
                     "inspector-subtitles--dark-frame--dark.png"] {
            let ab = try Data(contentsOf: dirAB.appendingPathComponent(name))
            let ba = try Data(contentsOf: dirBA.appendingPathComponent(name))
            #expect(!ab.isEmpty && ab == ba, "\(name) differed between AB and BA render orders")
        }
        for name in ["inspector-subtitles--bright-frame--dark.png",
                     "inspector-subtitles--dark-frame--dark.png"] {
            let afterLeaky = try Data(contentsOf: dirAB.appendingPathComponent(name))
            let alone = try Data(contentsOf: dirAlone.appendingPathComponent(name))
            #expect(!alone.isEmpty && afterLeaky == alone, "\(name) after osd-hold-backward/inspector-subtitles-ai-delete-failed differed from alone")
        }

        // Also verify homeFixture.reset() does not leak updateNotice across home surfaces.
        #expect(FlayerRenderUI.run(arguments: ["--render-ui", "--out", dirHomeAB.path,
                                               "--surface", "home-update-notice",
                                               "--surface", "home-few",
                                               "--appearance", "dark"]) == 0)
        #expect(FlayerRenderUI.run(arguments: ["--render-ui", "--out", dirHomeBA.path,
                                               "--surface", "home-few",
                                               "--surface", "home-update-notice",
                                               "--appearance", "dark"]) == 0)
        for name in ["home-few--dark.png", "home-update-notice--dark.png"] {
            let ab = try Data(contentsOf: dirHomeAB.appendingPathComponent(name))
            let ba = try Data(contentsOf: dirHomeBA.appendingPathComponent(name))
            #expect(!ab.isEmpty && ab == ba, "\(name) differed between home AB and BA render orders")
        }
    }

    @Test func renderOptionsDoNotLeakAcrossSurfacesOrTouchDiskViaInMemoryDefaults() throws {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-render-inmem-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let root = try FlayerUITestEnvironment.prepareRoot(in: work)
        let suite = FlayerUITestEnvironment.suiteName(for: root)
        let plist = FlayerIsolatedDefaults.preferencesDirectory.appendingPathComponent(suite + ".plist")
        #expect(!FileManager.default.fileExists(atPath: plist.path))

        let inMemory = FlayerInMemoryDefaults()
        try FlayerUITestEnvironment.$renderRoot.withValue(root) {
            try FlayerUITestEnvironment.$renderDefaults.withValue(inMemory) {
                let preferences = FlayerPreferencesStore(fileURL: FlayerPreferencesStore.fileURL)
                try FlayerPreferencesStore.$scopedStore.withValue(preferences) {
                    let fixture = try FlayerRenderFixture(work: work)
                    defer { fixture.library.close() }

                    // Surface A switches an interface option on, triggering FlayerUIOptions.save().
                    fixture.session.ui.options.playbackInfoOverlay = true
                    fixture.session.ui.options.playlistStyle = 3
                    #expect(FlayerUIOptions.load().playbackInfoOverlay)
                    #expect(FlayerUIOptions.load().playlistStyle == 3)
                    #expect(UserDefaults.standard.persistentDomain(forName: suite) == nil, "live save never creates a persistent domain")
                    #expect(!FileManager.default.fileExists(atPath: plist.path), "live save never creates a plist file")

                    // Before Surface B builds, reset() clears both the session options and the in-memory defaults store.
                    fixture.reset()
                    #expect(fixture.session.ui.options == FlayerUIOptions())
                    #expect(FlayerUIOptions.load() == FlayerUIOptions())
                    #expect(inMemory.isEmpty)
                    let freshState = FlayerUIState()
                    #expect(!freshState.options.playbackInfoOverlay && freshState.options.playlistStyle == 0)
                }
            }
        }
        #expect(UserDefaults.standard.persistentDomain(forName: suite) == nil)
        #expect(!FileManager.default.fileExists(atPath: plist.path))
    }

    /// The shell fixtures switch the 影视 master switch and the cinema on only to draw the sidebar and the top row: building and laying
    /// them out must not create the 影视 store or the cinema service.
    @Test func theShellFixturesCreateNoBackendObject() throws {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-render-shell-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let root = try FlayerUITestEnvironment.prepareRoot(in: work)
        let inMemory = FlayerInMemoryDefaults()
        try FlayerUITestEnvironment.$renderRoot.withValue(root) {
            try FlayerUITestEnvironment.$renderDefaults.withValue(inMemory) {
                let preferences = FlayerPreferencesStore(fileURL: FlayerPreferencesStore.fileURL)
                try FlayerPreferencesStore.$scopedStore.withValue(preferences) {
                    let fixture = try FlayerRenderFixture(work: work)
                    defer { fixture.library.close() }
                    let names = ["shell-sidebar-cinema", "shell-narrow-700-cinema", "shell-narrow-520-cinema", "shell-narrow-520-cinema-large-text", "shell-sidebar-hidden"]
                    for name in names {
                        let surface = try #require(FlayerRenderSurfaces.all.first { $0.name == name }, "\(name)")
                        let env = FlayerRenderEnv(fixture: fixture, options: FlayerRenderOptions(), appearance: .light, frame: nil, size: surface.size)
                        let built = try surface.build(env)
                        built.view.frame = NSRect(origin: .zero, size: built.size ?? surface.size)
                        built.view.layoutSubtreeIfNeeded()
                        let session = try fixture.homeFixture().session
                        #expect(!session.hasVodLoaded, "\(name): no 影视 store")
                        #expect(!session.hasCinemaLoaded, "\(name): no cinema service")
                        #expect(!fixture.session.hasVodLoaded && !fixture.session.hasCinemaLoaded, "\(name): the main session neither")
                    }
                }
            }
        }
    }
}
