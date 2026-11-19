import Foundation
import Testing
@testable import Flayer

/// Tunable `#define` values: the sharpening family's levels, cache copies of the bundled files, validation of
/// values, persistence, and the loud failure when a shader of a stack cannot be loaded.
@Suite("Shader tunables")
@MainActor struct ShaderTunableTests {
    private static let family = ["sharpen", "sharpenComplex", "sharpenComplex2", "edgeSharpenJimRo", "sharpenComplexOutput"]

    private func scratch() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-tunables-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func defineLines(_ text: String) -> [String] { text.components(separatedBy: "\n").filter { $0.hasPrefix("#define ") } }

    @Test func theSharpeningFamilyDeclaresThreeTunables() throws {
        for id in Self.family {
            let entry = try #require(MPVShaderLibrary.entries.first { $0.id == id }, Comment(rawValue: id))
            let tunables: [MPVShaderTunable] = try #require(entry.tunables, "\(id) declares tunables")
            #expect(tunables.map(\.define) == ["STRENGTH", "LIMIT_MARGIN", "LIMIT_SOFT"])
            #expect(tunables[0].minimum == 0 && tunables[0].maximum == 2 && tunables[0].defaultValue == 1)
            #expect(tunables[1].minimum == -1 && tunables[1].maximum == 0.2 && tunables[1].defaultValue == -1)
            #expect(tunables[2].integer && tunables[2].minimum == 0 && tunables[2].maximum == 1 && tunables[2].defaultValue == 1)
            #expect(tunables.allSatisfy { !$0.label.isEmpty })
            #expect(MPVShaderLibrary.supportsSharpenLevels(id))
            // The catalog default is what the bundled file says.
            let file = try MPVShaderLibrary.resolve(id)
            let text = try String(contentsOf: file, encoding: .utf8)
            #expect(defineLines(text).contains("#define STRENGTH 1.0") && defineLines(text).contains("#define LIMIT_MARGIN -1.0")
                    && defineLines(text).contains("#define LIMIT_SOFT 1"), "\(id) file defaults match the catalog")
        }
        #expect(!MPVShaderLibrary.supportsSharpenLevels("invert") && !MPVShaderLibrary.supportsSharpenLevels("anime4kClamp"))
    }

    @Test func levelsMapToTheSpecifiedValues() {
        #expect(ShaderSharpenLevel.allCases == [.subtle, .standard, .strong, .original])
        let pairs = ShaderSharpenLevel.allCases.map { ($0.strength, $0.limitMargin) }
        #expect(pairs.map(\.0) == [0.1, 0.25, 0.5, 1.0] && pairs.map(\.1) == [0.01, 0.03, 0.05, -1])
        #expect(ShaderSharpenLevel.matching(ShaderSharpenLevel.strong.tunables) == .strong)
        #expect(ShaderSharpenLevel.matching(["STRENGTH": 0.3, "LIMIT_MARGIN": 0.03]) == nil)
        #expect(MPVShaderLibrary.effectiveTunables("sharpen", stored: nil) == ShaderSharpenLevel.standard.tunables, "Standard is the default level")
        #expect(MPVShaderLibrary.effectiveTunables("sharpen", stored: ShaderSharpenLevel.strong.tunables) == ShaderSharpenLevel.strong.tunables)
        #expect(MPVShaderLibrary.effectiveTunables("invert", stored: nil).isEmpty)
    }

    @Test func defaultValuesResolveToTheBundledFileWithoutWritingACopy() throws {
        let cache = try scratch(); defer { try? FileManager.default.removeItem(at: cache) }
        let bundled = try MPVShaderLibrary.resolve("sharpenComplex")
        let same = try MPVShaderLibrary.resolve("sharpenComplex", tunables: ["STRENGTH": 1, "LIMIT_MARGIN": -1, "LIMIT_SOFT": 1], cacheRoot: cache)
        #expect(same == bundled)
        #expect(try MPVShaderLibrary.resolve("sharpenComplex", tunables: ShaderSharpenLevel.original.tunables, cacheRoot: cache) == bundled)
        let written = (try? FileManager.default.contentsOfDirectory(atPath: cache.path)) ?? []
        #expect(written.isEmpty, "No copy for default values")
    }

    @Test func aChangedValueWritesAValidatedCopyWithOnlyThoseLinesRewritten() throws {
        let cache = try scratch().appendingPathComponent("not-yet-created/Shaders")
        defer { try? FileManager.default.removeItem(at: cache.deletingLastPathComponent().deletingLastPathComponent()) }
        for id in Self.family {
            let original = try String(contentsOf: MPVShaderLibrary.resolve(id), encoding: .utf8)
            let copyURL = try MPVShaderLibrary.resolve(id, tunables: ShaderSharpenLevel.standard.tunables, cacheRoot: cache)
            #expect(copyURL.deletingLastPathComponent().resolvingSymlinksInPath().path == cache.resolvingSymlinksInPath().path, "Created on demand, inside the root")
            #expect(copyURL.lastPathComponent.hasPrefix(id + "-") && copyURL.pathExtension == "glsl")
            let permissions = try FileManager.default.attributesOfItem(atPath: copyURL.path)[.posixPermissions] as? Int
            #expect(permissions == 0o644)
            let copy = try String(contentsOf: copyURL, encoding: .utf8)
            let before = original.components(separatedBy: "\n"), after = copy.components(separatedBy: "\n")
            #expect(before.count == after.count)
            let changed = zip(before, after).filter { $0 != $1 }.map(\.1)
            #expect(changed == ["#define STRENGTH 0.25", "#define LIMIT_MARGIN 0.03"], "\(id): only the matching defines change, got \(changed)")
            try MPVBackend.validateShaderFile(at: copyURL)
            // Same values, same file; other values, another file.
            #expect(try MPVShaderLibrary.resolve(id, tunables: ShaderSharpenLevel.standard.tunables, cacheRoot: cache) == copyURL)
            #expect(try MPVShaderLibrary.resolve(id, tunables: ShaderSharpenLevel.strong.tunables, cacheRoot: cache) != copyURL)
        }
        // An integer define is written without a decimal point, and a hard clamp is one more changed line.
        let hard = try MPVShaderLibrary.resolve("sharpen", tunables: ["LIMIT_SOFT": 0], cacheRoot: cache)
        let text = try String(contentsOf: hard, encoding: .utf8)
        #expect(defineLines(text).contains("#define LIMIT_SOFT 0") && defineLines(text).contains("#define STRENGTH 1.0"))
    }

    @Test func copiesDoNotDependOnTheLocale() throws {
        #expect(MPVShaderLibrary.defineLiteral(0.03, integer: false) == "0.03")
        #expect(MPVShaderLibrary.defineLiteral(-1, integer: false) == "-1.0")
        #expect(MPVShaderLibrary.defineLiteral(1, integer: true) == "1")
        let swapped = String(format: "%.2f", locale: Locale(identifier: "de_DE"), 0.03)
        #expect(swapped.contains(","), "The locale really would have used a comma")
        #expect(!MPVShaderLibrary.defineLiteral(0.03, integer: false).contains(","))
    }

    @Test func valuesOutsideTheRangeAndUndeclaredDefinesAreRejected() throws {
        let cache = try scratch(); defer { try? FileManager.default.removeItem(at: cache) }
        func rejects(_ id: String, _ values: [String: Double], _ comment: Comment) {
            #expect(throws: FlayerError.self, comment) { _ = try MPVShaderLibrary.resolve(id, tunables: values, cacheRoot: cache) }
        }
        rejects("sharpen", ["STRENGTH": 2.5], "above the maximum")
        rejects("sharpen", ["STRENGTH": -0.1], "below the minimum")
        rejects("sharpen", ["LIMIT_MARGIN": 0.3], "margin above 0.2")
        rejects("sharpen", ["LIMIT_MARGIN": -1.5], "margin below -1")
        rejects("sharpen", ["LIMIT_SOFT": 2], "soft flag out of range")
        rejects("sharpen", ["STRENGTH": .nan], "not finite")
        rejects("sharpen", ["STRENGTH": .infinity], "not finite")
        rejects("sharpen", ["NOT_DECLARED": 1], "a define the catalog does not declare")
        rejects("sharpen", ["STRENGTH": 0.5, "effectWidth": 1], "a parameter name is not a define")
        rejects("invert", ["STRENGTH": 0.5], "a shader without tunables")
        rejects("sharpen", ["STRENGTH": 0.5, "NOT_DECLARED": 1], "one bad value rejects the whole set")
        #expect(!FileManager.default.fileExists(atPath: cache.appendingPathComponent("sharpen-").path))
        #expect((try? FileManager.default.contentsOfDirectory(atPath: cache.path))?.isEmpty ?? true, "Nothing was written for rejected values")
        // The bundled file's SHA-256 is still verified first: a user shader is not tunable.
        let user = try scratch(); defer { try? FileManager.default.removeItem(at: user) }
        try "//!HOOK MAIN\n//!BIND HOOKED\n#define STRENGTH 1.0\nvec4 hook() { return HOOKED_tex(HOOKED_pos); }\n"
            .write(to: user.appendingPathComponent("mine.glsl"), atomically: true, encoding: .utf8)
        #expect(throws: FlayerError.self) { _ = try MPVShaderLibrary.resolve("mine", userRoot: user, tunables: ["STRENGTH": 0.5], cacheRoot: cache) }
    }

    @Test func aSymbolicLinkInTheCacheIsNotFollowedOut() throws {
        let cache = try scratch(); defer { try? FileManager.default.removeItem(at: cache) }
        let outside = try scratch(); defer { try? FileManager.default.removeItem(at: outside) }
        let probe = try MPVShaderLibrary.resolve("sharpen", tunables: ShaderSharpenLevel.standard.tunables, cacheRoot: cache)
        let target = outside.appendingPathComponent("victim.glsl")
        try "keep".write(to: target, atomically: true, encoding: .utf8)
        try FileManager.default.removeItem(at: probe)
        try FileManager.default.createSymbolicLink(at: probe, withDestinationURL: target)
        #expect(throws: FlayerError.self) { _ = try MPVShaderLibrary.resolve("sharpen", tunables: ShaderSharpenLevel.standard.tunables, cacheRoot: cache) }
        #expect(try String(contentsOf: target, encoding: .utf8) == "keep")
    }

    // MARK: Preferences and the service

    private func makeService(cache: URL, folder: URL) throws -> (FlayerVideoCommandService, PlaybackCoordinator, UserDefaults, String) {
        let suite = "flayer.tunables." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")), commandDefaults: defaults)
        let service = FlayerVideoCommandService(coordinator: c, defaults: defaults, shaderCacheRoot: cache)
        c.commandRuntime?.videoService = service
        return (service, c, defaults, suite)
    }

    @Test func oldPreferencesStillDecodeAndTheNewFieldRoundTrips() throws {
        let old = #"{"preShaders":["sharpen"],"postShaders":[],"keepAspect":false}"#
        let decoded = try JSONDecoder().decode(FlayerVideoCommandService.Preferences.self, from: Data(old.utf8))
        #expect(decoded.shaderTunables == nil && decoded.preShaders == ["sharpen"] && !decoded.keepAspect)
        var prefs = FlayerVideoCommandService.Preferences()
        prefs.shaderTunables = ["sharpen": ShaderSharpenLevel.strong.tunables]
        let again = try JSONDecoder().decode(FlayerVideoCommandService.Preferences.self, from: JSONEncoder().encode(prefs))
        #expect(again == prefs && again.shaderTunables?["sharpen"]?["STRENGTH"] == 0.5)
    }

    @Test func shaderPathsApplyTheStandardLevelThenTheStoredOne() async throws {
        let folder = try scratch(); defer { try? FileManager.default.removeItem(at: folder) }
        let cache = folder.appendingPathComponent("cache")
        let (service, c, defaults, suite) = try makeService(cache: cache, folder: folder)
        defer { defaults.removePersistentDomain(forName: suite) }
        service.update { $0.preShaders = ["sharpenComplex", "invert"]; $0.postShaders = ["sharpenComplexOutput"] }
        let bundledInvert = try MPVShaderLibrary.resolve("invert").path
        let standard = service.shaderPaths
        #expect(standard.count == 3 && standard[1] == bundledInvert)
        #expect(standard[0].hasPrefix(cache.resolvingSymlinksInPath().path + "/sharpenComplex-"), "Default level: a standard cache copy in the injected root")
        #expect(standard[2].contains("/sharpenComplexOutput-"))
        #expect(service.sharpenLevel(of: "sharpenComplex") == .standard && service.sharpenLevel(of: "invert") == nil)
        service.setSharpenLevel(.original, for: "sharpenComplex")
        #expect(service.shaderPaths[0] == (try MPVShaderLibrary.resolve("sharpenComplex").path), "Original is the bundled file")
        service.setSharpenLevel(.strong, for: "sharpenComplex")
        let strong = try String(contentsOfFile: service.shaderPaths[0], encoding: .utf8)
        #expect(defineLines(strong).contains("#define STRENGTH 0.5") && defineLines(strong).contains("#define LIMIT_MARGIN 0.05"))
        #expect(service.sharpenLevel(of: "sharpenComplexOutput") == .standard, "Levels are per shader")
        // Stored with the other preferences; a new service reads it back.
        let reopened = FlayerVideoCommandService(coordinator: c, defaults: defaults, shaderCacheRoot: cache)
        #expect(reopened.sharpenLevel(of: "sharpenComplex") == .strong)
        await c.shutdown(); c.library.close()
    }

    @Test func aShaderThatCannotBeLoadedIsReportedOncePerChangeAndPlaybackContinues() async throws {
        let folder = try scratch(); defer { try? FileManager.default.removeItem(at: folder) }
        let (service, c, defaults, suite) = try makeService(cache: folder.appendingPathComponent("cache"), folder: folder)
        defer { defaults.removePersistentDomain(forName: suite) }
        var messages: [String] = []
        c.commandRuntime?.messageHandler = { messages.append($0) }
        service.update { $0.preShaders = ["invert", "noSuchShader-xyz", "anime4kClamp"] }
        #expect(service.shaderPaths.count == 2, "The rest of the chain still loads")
        try await service.applyShaders()
        let failure = try #require(service.shaderFailures.first)
        #expect(service.shaderFailures.count == 1 && failure.id == "noSuchShader-xyz" && !failure.reason.isEmpty, "The reason stays available for the inspector")
        #expect(messages.count == 1 && messages[0].contains("noSuchShader-xyz"), "One notice, naming the shader: \(messages)")
        try await service.applyShaders()
        try await service.applyShaders(reload: true)
        #expect(messages.count == 1, "The same failure is not announced again")
        service.update { $0.preShaders = ["invert", "noSuchShader-xyz", "alsoMissing"] }
        try await service.applyShaders()
        #expect(service.shaderFailures.map(\.id) == ["noSuchShader-xyz", "alsoMissing"] && messages.count == 2, "A changed failing set is announced")
        service.update { $0.preShaders = ["invert"] }
        try await service.applyShaders()
        #expect(service.shaderFailures.isEmpty && messages.count == 2, "Nothing to announce once the stack loads")
        service.update { $0.preShaders = ["invert", "noSuchShader-xyz"] }
        try await service.applyShaders()
        #expect(messages.count == 3, "Failing again after a clean stack is a new change")
        // A tampered bundled file is a failure too, not a silent skip.
        service.update { $0.preShaders = ["anime4kClamp"]; $0.shaderTunables = ["anime4kClamp": ["STRENGTH": 1]] }
        try await service.applyShaders()
        #expect(service.shaderFailures.map(\.id) == ["anime4kClamp"], "Values for a shader without tunables are refused loudly")
        await c.shutdown(); c.library.close()
    }

    @Test func debandSetsHoldTheMeasuredValues() {
        #expect(MPVDebandSet.standard == MPVDebandSet(iterations: 1, threshold: 35, range: 16, grain: 5))
        #expect(MPVDebandSet.strong == MPVDebandSet(iterations: 2, threshold: 60, range: 20, grain: 6))
        #expect(MPVDebandSet.standard.mutations == [.string("deband-iterations", "1"), .string("deband-threshold", "35"),
                                                    .string("deband-range", "16"), .string("deband-grain", "5")])
        #expect(MPVDebandSet.strong.mutations == [.string("deband-iterations", "2"), .string("deband-threshold", "60"),
                                                  .string("deband-range", "20"), .string("deband-grain", "6")])
    }
}
