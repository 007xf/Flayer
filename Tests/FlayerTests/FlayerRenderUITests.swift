import AppKit
import Foundation
import Testing
@testable import Flayer

@Suite("Offscreen interface snapshots", .serialized)
@MainActor struct FlayerRenderUITests {
    private var names: [String] { FlayerRenderSurfaces.all.map(\.name) }

    @Test func listContainsTheExpectedSurfacesAndNamesAreUnique() {
        let expected = ["home-first-launch", "home-many", "home-few", "home-drag-over", "home-narrow-700", "home-narrow-520", "home-scrolled", "home-recents-page", "match-dialog-results", "player-chrome", "player-paused", "player-live", "player-error", "player-ended", "player-ended-single", "player-ended-countdown", "osd-message", "osd-volume",
                        "overlay-palette", "overlay-quick-search-files", "overlay-translate", "inspector-playlist", "inspector-video-effects-smart",
                        "inspector-video-effects-custom", "dialog-text", "dialog-shader-chain-levels", "settings-general", "settings-advanced",
                        "panel-online-subtitles", "live-browser-start", "nas-webdav-files", "nas-media-server",
                        "settings-accounts", "settings-accounts-signed-in", "settings-accounts-google", "accounts-google-notice", "login-window",
                        "login-window-blocked", "login-window-google"]
        for name in expected { #expect(names.contains(name), "missing surface \(name)") }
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

    /// Gated: it builds a session and hosts real views (FLAYER_RENDER_UI_TEST=1). The command makes the isolated data root
    /// process-wide (the environment is read once), so run this test in its own `swift test --filter` process.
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
    /// mode that save lands in the run's own preferences domain, which lives outside the work folder and must not outlive the run.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FLAYER_RENDER_UI_TEST"] == "1"))
    func aRenderRunLeavesNoPreferencesDomainBehind() throws {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-render-prefs-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: out) }
        #expect(FlayerRenderUI.run(arguments: ["--render-ui", "--out", out.path, "--surface", "hud-playback-info", "--appearance", "dark"]) == 0)
        let suite = try #require(FlayerUITestEnvironment.suiteName, "the run has an isolated data root")
        #expect(suite.hasPrefix("flayer.system.tests.ui."))
        let remaining = UserDefaults.standard.persistentDomain(forName: suite)
        #expect(remaining?["flayer.ui.options.v1"] == nil, "the interface options saved by the run are gone with it")
        #expect(remaining == nil || remaining?.isEmpty == true, "no preferences domain is left for the run's suite")
        let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Preferences/" + suite + ".plist")
        #expect(!FileManager.default.fileExists(atPath: file.path), "no preferences file is left for the run's suite")
    }
}
