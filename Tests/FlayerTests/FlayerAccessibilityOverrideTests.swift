import SwiftUI
import Testing
@testable import Flayer

/// The one layer that decides Reduce Motion, Reduce Transparency and Increase Contrast for the front end, and the snapshot flags
/// that drive it.
@Suite("Flayer accessibility override")
struct FlayerAccessibilityOverrideTests {
    private static let sources = FlayerLocalizationTests.root.appendingPathComponent("Sources/Flayer/Flayer")

    @Test func overridesWinAndNilFallsBackToTheSystem() {
        var environment = EnvironmentValues()
        // Nothing overridden: the system values (the default environment says "off" for all three).
        environment.flayerAccessibility = .none
        #expect(!environment.flayerReduceMotion && !environment.flayerReduceTransparency && !environment.flayerIncreaseContrast)
        environment.flayerAccessibility = .init(reduceMotion: true, reduceTransparency: nil, increaseContrast: true)
        #expect(environment.flayerReduceMotion && environment.flayerIncreaseContrast && !environment.flayerReduceTransparency)
        // An explicit false beats the system setting too.
        environment._accessibilityReduceMotion = true
        environment.flayerAccessibility = .init(reduceMotion: false)
        #expect(!environment.flayerReduceMotion)
        environment.flayerAccessibility = .none
        #expect(environment.flayerReduceMotion)
    }

    @Test func theTokenFollowsTheOverrideForContrast() {
        var environment = EnvironmentValues()
        environment.flayerAccessibility = .init(increaseContrast: true)
        let strong = FlayerToken(role: .hairline).resolve(in: environment)
        environment.flayerAccessibility = .init(increaseContrast: false)
        let normal = FlayerToken(role: .hairline).resolve(in: environment)
        #expect(strong != normal)
    }

    @Test func processWideOverrideIsTheEnvironmentDefault() {
        let saved = FlayerAccessibility.overrides
        defer { FlayerAccessibility.overrides = saved }
        FlayerAccessibility.overrides = .init(reduceMotion: true, reduceTransparency: true, increaseContrast: false)
        #expect(FlayerAccessibility.reduceMotion && FlayerAccessibility.reduceTransparency && !FlayerAccessibility.increaseContrast)
        let environment = EnvironmentValues()
        #expect(environment.flayerReduceMotion && environment.flayerReduceTransparency && !environment.flayerIncreaseContrast)
    }

    @Test func snapshotFlagsParseAndNameTheFile() throws {
        let names = ["home-many"]
        let options = try FlayerRenderOptions.parse(["--render-ui", "--out", "/tmp/x", "--reduce-transparency", "--text-size", "largest"], knownSurfaces: names)
        #expect(options.reduceTransparency && options.textSize == .largest)
        #expect(options.accessibilityFlags == ["reduce-transparency", "text-size-largest"])
        #expect(try FlayerRenderOptions.parse(["--render-ui", "--out", "/tmp/x", "--text-size", "更大"], knownSurfaces: names).textSize == .larger)
        #expect(try FlayerRenderOptions.parse(["--render-ui", "--out", "/tmp/x"], knownSurfaces: names).accessibilityFlags.isEmpty)
        #expect(throws: FlayerRenderOptions.ParseError.self) { try FlayerRenderOptions.parse(["--render-ui", "--out", "/tmp/x", "--text-size", "huge"], knownSurfaces: names) }
        #expect(throws: FlayerRenderOptions.ParseError.self) { try FlayerRenderOptions.parse(["--render-ui", "--out", "/tmp/x", "--text-size"], knownSurfaces: names) }
    }

    /// Nothing under Sources/Flayer/Flayer may read the system switches itself: a variant rendered by the snapshot command would
    /// then differ from what the view does. The helper in FlayerTokens.swift is the one place that does.
    @Test func noFrontEndFileReadsTheSystemValuesDirectly() throws {
        let forbidden = ["accessibilityReduceMotion", "accessibilityReduceTransparency", "colorSchemeContrast",
                         "accessibilityDisplayShouldReduceMotion", "accessibilityDisplayShouldReduceTransparency",
                         "accessibilityDisplayShouldIncreaseContrast", "accessibilityContrast"]
        let walker = try #require(FileManager.default.enumerator(at: Self.sources, includingPropertiesForKeys: nil))
        var checked = 0
        for case let url as URL in walker where url.pathExtension == "swift" {
            checked += 1
            let name = url.lastPathComponent
            let text = try String(contentsOf: url, encoding: .utf8)
            if name == "FlayerTokens.swift" {
                // Allowed only inside the helper block.
                let start = try #require(text.range(of: "struct FlayerAccessibilityOverride"))
                let end = try #require(text.range(of: "enum FlayerSpace"))
                let outside = String(text[text.startIndex..<start.lowerBound]) + String(text[end.lowerBound...])
                for word in forbidden { #expect(!outside.contains(word), "FlayerTokens.swift reads \(word) outside the accessibility helper") }
            } else {
                for word in forbidden { #expect(!text.contains(word), "\(name) reads \(word) directly; use the flayer* environment values") }
            }
        }
        #expect(checked > 40)
    }
}
