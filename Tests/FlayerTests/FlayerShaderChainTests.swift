import Foundation
import Testing
@testable import Flayer

/// Every bundled shader (the 34 classic ports and the upscalers) and every user
/// `.glsl` file can be put into a stack, in any order, not only the presets.
@Suite("Shader chain editor")
@MainActor struct FlayerShaderChainTests {
    private func emptyFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-shaders-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @Test func everyBundledShaderIsOfferedWithAChineseName() throws {
        let folder = try emptyFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let choices = MPVShaderLibrary.choices(userRoot: folder)
        let classic = choices.filter { $0.group == .classic }
        #expect(classic.count == (CompatibilityPack.shaderPortsInstalled ? 34 : 20), "34 with the compatibility pack, the 20 shared ports without")
        #expect(choices.filter { $0.group == .quality }.count == 17)
        #expect(Set(choices.map(\.id)).count == choices.count, "Identifiers are unique")
        let untranslated = classic.filter { choice in !choice.name.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) } }
        #expect(untranslated.isEmpty, "No Chinese name: \(untranslated.map(\.id))")
        #expect(choices.filter { $0.unavailableReason != nil }.isEmpty, "Every bundled shader can run on macOS OpenGL")
        let removed: Set<String> = ["nnedi3N16", "artcnnC4F32", "krigBilateral"]
        #expect(removed.isDisjoint(with: Set(choices.map(\.id))))
        #expect(choices.first { $0.id == "artcnnC4F16" }?.note == FlayerL10n.display("开销很大，仅适合 480p 及以下的片源"))
        for choice in choices where choice.unavailableReason == nil {
            #expect(throws: Never.self, "\(choice.id) resolves to a verified file") { _ = try MPVShaderLibrary.resolve(choice.id, userRoot: folder) }
        }
    }

    @Test func userFolderGlslFilesFollowTheBundledShaders() throws {
        let folder = try emptyFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let shader = "//!HOOK MAIN\n//!BIND HOOKED\nvec4 hook() { return HOOKED_tex(HOOKED_pos); }\n"
        for name in ["myGlow.glsl", "a-first.glsl", "bad name.glsl", "invert.glsl", "notes.txt", "upper.GLSL"] {
            try shader.write(to: folder.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        let user = MPVShaderLibrary.choices(userRoot: folder).filter { $0.group == .user }
        #expect(user.map(\.id) == ["a-first", "myGlow"], "Unsafe names, bundled names and other extensions are skipped")
        #expect(try MPVShaderLibrary.resolve("myGlow", userRoot: folder).lastPathComponent == "myGlow.glsl")
    }

    @Test func chainEditsKeepOrderAndAllowRepeats() {
        var chain = FlayerShaderChain(["sharpen", "denoise"])
        chain.append("sharpen")
        #expect(chain.shaderIDs == ["sharpen", "denoise", "sharpen"])
        chain.move(at: 2, by: -1)
        #expect(chain.shaderIDs == ["sharpen", "sharpen", "denoise"])
        chain.move(at: 0, by: -1)
        #expect(chain.shaderIDs == ["sharpen", "sharpen", "denoise"], "Moving past the top is a no-op")
        chain.move(at: 0, by: 5)
        #expect(chain.shaderIDs == ["sharpen", "denoise", "sharpen"], "Clamped to the end")
        chain.remove(at: 1)
        chain.remove(at: 9)
        #expect(chain.shaderIDs == ["sharpen", "sharpen"])
        #expect(Set(chain.links.map(\.id)).count == 2, "Repeated shaders are separate rows")
        chain.replace(with: ["anime4kClamp", "anime4kRestoreM"])
        #expect(chain.shaderIDs == ["anime4kClamp", "anime4kRestoreM"])
    }

    @Test func missingAndUnsupportedShadersAreFlagged() throws {
        let folder = try emptyFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let chain = FlayerShaderChain(["sharpen", "artcnnC4F32", "needsAnotherMac", "deletedUserShader"])
        let unsupported = MPVShaderChoice(id: "needsAnotherMac", name: "x", group: .quality, unavailableReason: "unsupported here")
        let problems = chain.problems(in: MPVShaderLibrary.choices(userRoot: folder) + [unsupported])
        #expect(problems["sharpen"] == nil)
        #expect(problems["needsAnotherMac"] == "unsupported here")
        #expect(problems["artcnnC4F32"]?.contains("找不到") == true, "A removed shader is reported as missing, not run")
        #expect(problems["deletedUserShader"]?.contains("找不到") == true)
    }

    @Test func settingsPickerShowsPresetOrCustom() {
        // The CAS preset is gone in every edition; the RAVU preset exists in every edition.
        #expect(!MPVShaderLibrary.presets.contains { $0.id == "flayer.shaders.cas" })
        let preset = MPVShaderLibrary.presets.first { $0.id == "flayer.shaders.ravu" }!
        #expect(ShaderChainSettingsSection.presetTag(for: []) == "")
        #expect(ShaderChainSettingsSection.presetTag(for: preset.shaderIDs) == preset.id)
        #expect(ShaderChainSettingsSection.presetTag(for: ["invert", "sharpen"]) == ShaderChainSettingsSection.customTag)
        #expect(ShaderChainSummary.describe(["invert", "sharpen"], enabled: true) == "反色 → 锐化（3×3）")
        #expect(ShaderChainSummary.describe(["invert"], enabled: false) == "已停用：反色")
        #expect(ShaderChainSummary.describe([], enabled: true) == "无")
    }

    @Test func presetsOnlyReferenceShadersThatExist() {
        let available = Set(MPVShaderLibrary.entries.map(\.id))
        for preset in MPVShaderLibrary.presets { #expect(preset.shaderIDs.allSatisfy(available.contains), "\(preset.id)") }
        #expect(MPVShaderLibrary.presets.count == 12, "No preset depends on the compatibility pack: 12 in both editions")
    }

    @Test func presetsFollowTheSpecifiedOrderAndChains() {
        let presets = MPVShaderLibrary.presets
        #expect(presets.map(\.id) == ["flayer.shaders.off", "flayer.shaders.fsrcnnx", "flayer.shaders.ravu", "flayer.shaders.ssimUp",
                                      "flayer.shaders.animeC", "flayer.shaders.animeA", "flayer.shaders.animeB", "flayer.shaders.sharpen",
                                      "flayer.shaders.sharpenOutput", "flayer.shaders.denoiseLight", "flayer.shaders.denoiseStrong",
                                      "flayer.shaders.ssimDown"])
        func chain(_ id: String) -> [String] { presets.first { $0.id == id }?.shaderIDs ?? [] }
        let tail = ["anime4kAutoDownscalePreX2", "anime4kAutoDownscalePreX4", "anime4kUpscaleS", "cflLite"]
        #expect(chain("flayer.shaders.animeC") == ["anime4kClamp", "anime4kUpscaleDenoiseM"] + tail)
        #expect(chain("flayer.shaders.animeA") == ["anime4kClamp", "anime4kRestoreM", "anime4kUpscaleM"] + tail)
        #expect(chain("flayer.shaders.animeB") == ["anime4kClamp", "anime4kRestoreSoftM", "anime4kUpscaleM"] + tail)
        #expect(chain("flayer.shaders.fsrcnnx") == ["fsrcnnx8"] && chain("flayer.shaders.ravu") == ["ravuLiteR3"])
        #expect(chain("flayer.shaders.sharpen") == ["sharpenComplex"] && chain("flayer.shaders.sharpenOutput") == ["sharpenComplexOutput"])
        #expect(chain("flayer.shaders.denoiseLight") == ["nlmeansLightLQ"] && chain("flayer.shaders.denoiseStrong") == ["nlmeansLQ"])
        #expect(chain("flayer.shaders.ssimUp") == ["ssimSuperRes"] && chain("flayer.shaders.ssimDown") == ["ssimDownscaler"])
        #expect(chain("flayer.shaders.off").isEmpty)
    }

    @Test func editorCommandsExistInTheCatalog() throws {
        let ids = Set(try CommandCatalog().records.map(\.id))
        for id in [ShaderChainCommands.editPre, ShaderChainCommands.editPost, ShaderChainCommands.openFolder] {
            #expect(ids.contains(id.rawValue), "\(id.rawValue)")
        }
    }
}
