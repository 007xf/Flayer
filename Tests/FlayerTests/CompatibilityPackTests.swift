import Foundation
import Metal
import Testing
@testable import Flayer

/// The compatibility pack (14 effects and the legacy language tables) is present in the full
/// edition and absent from the public source export and the public edition built from it.
/// The 19 MPC-HC ports and the Flayer original bt601To709 ship in both. Each test asserts the
/// exact contract of one state.
@Suite("Compatibility pack")
struct CompatibilityPackTests {
    private nonisolated static let ports = CompatibilityPack.shaderPortsInstalled
    private nonisolated static let ini = CompatibilityPack.legacyLanguageTablesInstalled
    private nonisolated static let metal = MTLCreateSystemDefaultDevice() != nil
    private nonisolated static let packEffects: Set<String> = ["adaptiveSharpen", "adaptiveSharpenCAS", "displayLessThan16", "edgeSharpen",
        "flipH", "flipV", "lcdAngle", "maskBox", "remap16_235", "sharpenFlou", "sharpen3x3", "sharpen5x5", "undot", "unsharpMask"]

    // MARK: Both editions

    @Test func theNineteenMPCHCPortsAreAlwaysPresentInEveryLayer() throws {
        let metalIDs = Set(MetalEffectLibrary.builtins.map(\.id))
        let glslIDs = Set(MPVShaderLibrary.entries.filter { $0.kind == "mpc-hc-port" }.map(\.id))
        #expect(glslIDs.count == 19)
        #expect(!glslIDs.contains("lcdAngle") && !glslIDs.contains("bt601To709"), "these two ids belong to the pack or to a different kind")
        #expect(glslIDs.isSubset(of: metalIDs), "Every cataloged MPC-HC port has a Metal effect")
        for entry in MPVShaderLibrary.entries where entry.kind == "mpc-hc-port" {
            #expect(entry.license == "GPL-3.0-or-later (MPC-HC)")
            #expect(entry.sourceSHA256?.count == 64 && entry.upstreamCommit?.count == 40, "\(entry.id)")
            let source = try String(contentsOf: MPVShaderLibrary.resolve(entry.id), encoding: .utf8)
            #expect(source.hasPrefix("// Flayer - port of the MPC-HC shader "), "\(entry.id)")
            #expect(source.contains("SPDX-License-Identifier: GPL-3.0-or-later") && source.contains("// Effect id: \(entry.id)"))
            #expect(!source.contains("classic effect") && !source.contains("PLACEHOLDER"))
        }
        for effect in MetalEffectLibrary.builtins where glslIDs.contains(effect.id) {
            #expect(effect.source.hasPrefix("// Flayer - port of the MPC-HC shader "), "\(effect.id)")
            #expect(!effect.source.contains("classic effect") && !effect.originalShaderFile.contains("classic effect"))
            #expect(effect.originalShaderFile.hasSuffix(".psh"), "\(effect.id)")
        }
    }

    @Test func metalEffectCountMatchesTheEdition() {
        #expect(MetalEffectLibrary.builtins.count == (Self.ports ? 34 : 20))
        #expect(Set(MetalEffectLibrary.builtins.map(\.id)).count == MetalEffectLibrary.builtins.count)
        #expect(CompatibilityPack.expectedEffectCount == (Self.ports ? 34 : 20))
        #expect(CompatibilityPack.packEffectCount == 14 && Self.packEffects.count == 14)
    }

    @Test func bt601To709IsAFlayerOriginalInEveryEdition() throws {
        let entry = try #require(MPVShaderLibrary.entries.first { $0.id == "bt601To709" })
        #expect(entry.kind == "flayer-original" && entry.isLocalPort && entry.license == "GPL-3.0-or-later")
        #expect(entry.sourceSHA256 == nil && entry.upstreamCommit == nil)
        let header = "// Flayer original, GPL-3.0-or-later. Implements the ITU-R BT.601 → BT.709 matrix correction."
        let glsl = try String(contentsOf: MPVShaderLibrary.resolve("bt601To709"), encoding: .utf8)
        let effect = try #require(MetalEffectLibrary.builtin(id: "bt601To709"))
        #expect(glsl.hasPrefix(header) && effect.source.hasPrefix(header))
        #expect(effect.parameters.isEmpty && effect.originalShaderFile.isEmpty)
        for text in [glsl, effect.source] { #expect(!text.contains("MPC-HC") && !text.contains("classic effect")) }
    }

    @Test(.enabled(if: metal))
    func resourceCopiesMatchTheCompiledInSourcesInBothEditions() throws {
        let report = try MetalEffectLibrary().verifyBundledResources()
        #expect(report.checked == (Self.ports ? 34 : 20))
        #expect(report.mismatched.isEmpty && report.missingResources.isEmpty, "\(report.summary)")
    }

    @Test func selfTestVideoPipelineReportMatchesTheEdition() {
        let report = MediaSelfTests.videoPipeline()
        #expect(report.passed, "\(report.failures)")
        #expect(report.checks.contains("classic effect catalog count \(Self.ports ? 34 : 20)"))
    }

    @Test func jsonLanguageTablesAreAlwaysPresent() {
        for locale in ["en", "zh-Hans"] {
            #expect(FlayerResources.bundle.url(forResource: locale, withExtension: "json", subdirectory: "Resources/Language") != nil, "\(locale).json")
        }
    }

    // MARK: Pack present (full edition)

    @Test(.enabled(if: ports))
    func fullEditionHasAllThirtyFourEffectsAndNoPackOnlyPreset() throws {
        let ids = Set(MetalEffectLibrary.builtins.map(\.id))
        #expect(ids.count == 34 && Self.packEffects.isSubset(of: ids))
        let local = MPVShaderLibrary.entries.filter { $0.kind == "local-metal-port" }
        #expect(Set(local.map(\.id)) == Self.packEffects)
        #expect(Set(MPVShaderLibrary.entries.filter(\.isLocalPort).map(\.id)) == ids, "GLSL catalog and Metal catalog agree")
        // The pack effects stay selectable in the chain editor, but no preset depends on them.
        #expect(MPVShaderLibrary.choices().contains { $0.id == "adaptiveSharpenCAS" })
        #expect(!MPVShaderLibrary.presets.contains { $0.id == "flayer.shaders.cas" })
        let packPresets = MPVShaderLibrary.presets.filter { !Set($0.shaderIDs).isDisjoint(with: Self.packEffects) }
        #expect(packPresets.isEmpty)
    }

    @Test(.enabled(if: ini))
    func legacyTablesAreBundledTogether() {
        for locale in ["en", "zh-Hans"] {
            #expect(FlayerResources.bundle.url(forResource: locale, withExtension: "ini", subdirectory: "Resources/Language") != nil, "\(locale).ini")
        }
    }

    // MARK: Pack absent (public edition)

    @Test(.enabled(if: !ports))
    @MainActor func withoutThePackItsEffectsAreUnavailableAndTheOthersWork() {
        for id in Self.packEffects {
            #expect(MetalEffectLibrary.builtin(id: id) == nil, "\(id)")
            if let library = MetalEffectLibrary.shared {
                #expect(throws: (any Error).self) { _ = try library.makeCIImageFilter(effectID: id) }
            }
        }
        #expect(MetalEffectLibrary.builtin(id: "invert") != nil)
        let pipeline = VideoEffectPipeline()
        #expect(pipeline.availableEffects.count == 20)
        pipeline.activate(effectID: "adaptiveSharpenCAS")
        pipeline.setActiveEffects(["adaptiveSharpenCAS", "unsharpMask", "invert"])
        #expect(pipeline.activeEffects.map(\.effectID) == ["invert"], "Unavailable effects are dropped, not activated")
    }

    @Test(.enabled(if: !ports))
    func withoutThePackNoLocalGLSLPortIsCatalogedOrResolvable() {
        #expect(MPVShaderLibrary.entries.filter { $0.kind == "local-metal-port" }.isEmpty)
        #expect(MPVShaderLibrary.entries.filter { !$0.isLocalPort }.count == 17, "Open-source shaders remain")
        let empty = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        for id in Self.packEffects { #expect(throws: FlayerError.self) { _ = try MPVShaderLibrary.resolve(id, userRoot: empty) } }
        #expect(!MPVShaderLibrary.presets.contains { $0.id == "flayer.shaders.cas" })
    }

    @Test(.enabled(if: !ini))
    @MainActor func withoutLegacyTablesLocalizationUsesTheJSONTables() {
        let localization = Localization(locale: "zh-Hans")
        #expect(localization.t("button.ok") == "确定", "JSON table is used")
        #expect(localization.t("312:1") == "312:1", "Unknown legacy keys fall back to the key")
        #expect(localization.t("Dialog(312):1") == "Dialog(312):1")
    }
}
