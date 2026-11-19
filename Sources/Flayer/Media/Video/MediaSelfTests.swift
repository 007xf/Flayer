//
//  MediaSelfTests.swift
//  Flayer
//
//  Dependency-free self-test hooks for the media layer (Video/Audio/Capture).
//  Lead owns Tests/; these static entry points are public so the test target
//  (or the in-app diagnostics window) can call them without XCTest coupling.
//  They are also useful in CI: they compile the whole classic Metal effect catalog,
//  verify that Resources/Shaders matches the compiled-in sources and exercise
//  the Core Image filter chain construction.
//

import Foundation
import AVFoundation
import CoreImage

// MARK: - Reports

public struct MetalShaderCatalogReport: Sendable {
    public let totalEffects: Int
    public let compiledEffects: Int
    public let failedEffects: [String]
    public let resourcesSynchronized: Bool
    public let resourceSummary: String
    public var passed: Bool { failures.isEmpty && resourcesSynchronized }
    public var failures: [String] { failedEffects }
    public var summary: String {
        "Metal catalog: \(compiledEffects)/\(totalEffects) compiled; resources: \(resourceSummary)"
    }
}

public struct VideoPipelineSelfTestReport: Sendable {
    public let checks: [String]
    public let failures: [String]
    public var passed: Bool { failures.isEmpty }
    public var summary: String {
        passed ? "VideoEffectPipeline: \(checks.count) checks passed"
               : "VideoEffectPipeline failures: \(failures.joined(separator: "; "))"
    }
}

public struct AudioSelfTestReport: Sendable {
    public let checks: [String]
    public let failures: [String]
    public var passed: Bool { failures.isEmpty }
    public var summary: String {
        passed ? "AudioProcessor: \(checks.count) checks passed"
               : "AudioProcessor failures: \(failures.joined(separator: "; "))"
    }
}

// MARK: - Self tests

public enum MediaSelfTests {
    /// Compiles every built-in Metal effect and verifies the bundled shader
    /// resources are byte-identical with the compiled-in sources.
    public static func metalShaderCatalog() -> MetalShaderCatalogReport {
        let effects = MetalEffectLibrary.builtins
        guard let library = MetalEffectLibrary.shared else {
            return MetalShaderCatalogReport(totalEffects: effects.count, compiledEffects: 0,
                                            failedEffects: ["Metal device unavailable"],
                                            resourcesSynchronized: false,
                                            resourceSummary: "Metal unavailable")
        }
        let results = library.verifyCompilation()
        let failures = results.filter { !$0.succeeded }.map { "\($0.effectID): \($0.message ?? "unknown")" }
        let sync = library.verifyBundledResources()
        return MetalShaderCatalogReport(totalEffects: effects.count,
                                        compiledEffects: results.filter { $0.succeeded }.count,
                                        failedEffects: failures,
                                        resourcesSynchronized: sync.isSynchronized,
                                        resourceSummary: sync.summary)
    }

    /// Exercises neutral detection and Core Image chain construction for the
    /// standard VideoSettings controls plus the classic effect catalog metadata.
    public static func videoPipeline() -> VideoPipelineSelfTestReport {
        var checks: [String] = []
        var failures: [String] = []

        let neutral = VideoSettings()
        if VideoEffectPipeline.isNeutral(settings: neutral) {
            checks.append("neutral defaults")
        } else {
            failures.append("default VideoSettings reported non-neutral")
        }
        if VideoEffectPipeline.buildFilterChain(settings: neutral).isEmpty {
            checks.append("neutral filter chain empty")
        } else {
            failures.append("neutral settings produced filters")
        }

        var procamp = VideoSettings()
        procamp.brightness = 0.1
        procamp.contrast = 1.2
        procamp.saturation = 1.3
        procamp.hue = 15
        procamp.gamma = 1.1
        procamp.sharpen = 0.4
        procamp.denoise = 0.3
        procamp.nightVision = true
        procamp.levels.inputMin = 0.05
        procamp.levels.inputMax = 0.95
        procamp.levels.outputMin = 0.02
        procamp.levels.outputMax = 0.98
        procamp.levels.gamma = 1.2
        let filters = VideoEffectPipeline.buildFilterChain(settings: procamp)
        if filters.count >= 8 {
            checks.append("standard chain filters=\(filters.count)")
        } else {
            failures.append("expected >= 8 filters for full settings, got \(filters.count)")
        }
        let described = VideoEffectPipeline.describeFilterChain(settings: procamp)
        if described.contains("nightVision") && described.contains("sharpen") {
            checks.append("chain description")
        } else {
            failures.append("chain description missing entries: \(described)")
        }
        if !VideoEffectPipeline.isNeutral(settings: procamp) {
            checks.append("non-neutral detection")
        } else {
            failures.append("modified settings reported neutral")
        }

        let catalog = MetalEffectLibrary.builtins
        let expected = CompatibilityPack.expectedEffectCount
        if catalog.count == expected {
            checks.append("classic effect catalog count \(expected)")
        } else {
            failures.append("expected \(expected) classic effects, got \(catalog.count)")
        }
        // Every effect names its upstream file, or is a Flayer original that says so and has none.
        if catalog.allSatisfy({ !$0.source.isEmpty && (($0.originalShaderFile.hasSuffix(".txt") || $0.originalShaderFile.hasSuffix(".psh"))
                || ($0.originalShaderFile.isEmpty && $0.portNotes.hasPrefix("Flayer original"))) }) {
            checks.append("catalog provenance")
        } else {
            failures.append("effect sources/provenance incomplete")
        }
        if catalog.allSatisfy({ effect in
            effect.parameters.allSatisfy { $0.kind.isAutomatic || $0.maximum >= $0.minimum }
        }) {
            checks.append("parameter ranges")
        } else {
            failures.append("invalid parameter ranges")
        }
        return VideoPipelineSelfTestReport(checks: checks, failures: failures)
    }

    /// Validates EQ band tables, presets, ReplayGain parsing and layout helpers.
    public static func audio() -> AudioSelfTestReport {
        var checks: [String] = []
        var failures: [String] = []

        let bands10 = AudioProcessor.bandFrequencies(count: 10)
        if bands10 == [31, 62, 125, 250, 500, 1000, 2000, 4000, 8000, 16000] {
            checks.append("10-band frequencies")
        } else {
            failures.append("unexpected 10-band frequencies: \(bands10)")
        }
        let bands20 = AudioProcessor.bandFrequencies(count: 20)
        if bands20.count == 20 && bands20.first == 25 && bands20.last == 20000 {
            checks.append("20-band frequencies")
        } else {
            failures.append("unexpected 20-band frequencies")
        }
        if AudioProcessor.equalizerPresets.count >= 10,
           AudioProcessor.preset(named: "Rock") != nil {
            checks.append("presets=\(AudioProcessor.equalizerPresets.count)")
        } else {
            failures.append("equalizer presets missing")
        }
        if AudioProcessor.parseReplayGainDB("REPLAYGAIN_TRACK_GAIN=-7.25 dB") == -7.25 {
            checks.append("replaygain parse")
        } else {
            failures.append("replaygain parse failed")
        }
        if AudioProcessor.describeLayout(channels: 6) == "5.1",
           AudioProcessor.describeLayout(channels: 2) == "stereo" {
            checks.append("channel layout labels")
        } else {
            failures.append("channel layout labels")
        }
        return AudioSelfTestReport(checks: checks, failures: failures)
    }

    /// Runs every self test and returns printable lines.
    public static func runAll() -> [String] {
        var lines: [String] = []
        let shader = metalShaderCatalog()
        lines.append(shader.summary)
        for failure in shader.failures { lines.append("  shader failure: " + failure) }
        let video = videoPipeline()
        lines.append(video.summary)
        for failure in video.failures { lines.append("  video failure: " + failure) }
        let audio = audio()
        lines.append(audio.summary)
        for failure in audio.failures { lines.append("  audio failure: " + failure) }
        return lines
    }
}
