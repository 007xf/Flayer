import Foundation
import Testing
@testable import Flayer

struct WhisperModelDiscoveryTests {
    @Test func mergesInjectedRootsAndOnlyAcceptsTopLevelRegularGGMLModels() async throws {
        let tree = try Fixture()
        defer { tree.cleanup() }
        let own = try tree.model(in: tree.installed, name: "ggml-installed.bin")
        let found = try tree.model(in: tree.external, name: "ggml-discovered.bin")
        let outside = try tree.model(in: tree.root, name: "ggml-outside.bin")
        _ = try tree.model(in: tree.external, name: "whisper.bin")
        _ = try tree.model(in: tree.external, name: "ggml-.bin")
        _ = try tree.model(in: tree.external, name: "ggml-wrong-magic.bin", magic: Data([1, 2, 3, 4]))
        _ = try tree.model(in: tree.external, name: "ggml-too-small.bin", bytes: 4)
        try Data().write(to: tree.external.appendingPathComponent("ggml-empty.bin"))
        _ = try tree.folder("external/ggml-directory.bin")
        let nested = try tree.folder("external/nested")
        _ = try tree.model(in: nested, name: "ggml-nested.bin")
        let link = tree.external.appendingPathComponent("ggml-link.bin")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        let before = try FileManager.default.contentsOfDirectory(atPath: tree.external.path).sorted()

        let discovery = WhisperModelDiscovery(modelFolder: tree.installed, roots: [tree.external, tree.external], catalogue: [])
        let models = try await discovery.refresh().models

        #expect(models.map(\.url) == [own, found])
        #expect(models.map(\.source) == [.flayer, .discovered(folder: tree.external)])
        #expect(models.map(\.verification) == [.unverified, .unverified])
        #expect(models.map(\.bytes) == [Fixture.modelBytes, Fixture.modelBytes])
        #expect(try FileManager.default.contentsOfDirectory(atPath: tree.external.path).sorted() == before)
    }

    @Test func checksCatalogueByHashAndCachesBothOutcomesUntilFileChanges() async throws {
        let tree = try Fixture()
        defer { tree.cleanup() }
        let catalogueName = "ggml-catalogue.bin"
        let renamed = try tree.model(in: tree.external, name: "ggml-renamed.bin")
        let impostor = try tree.model(in: tree.external, name: catalogueName, marker: 1)
        let originalDate = Date(timeIntervalSince1970: 1_600_000_000)
        try FileManager.default.setAttributes([.modificationDate: originalDate], ofItemAtPath: renamed.path)
        let entry = try Self.catalogueEntry(for: renamed, fileName: catalogueName)
        let counter = DigestCounter()
        let discovery = WhisperModelDiscovery(modelFolder: tree.installed, roots: [tree.external], catalogue: [entry]) {
            try counter.hash($0, shouldContinue: $1)
        }

        let first = try await discovery.refresh().models
        #expect(first.map(\.url) == [renamed, impostor])
        #expect(first.map(\.verification) == [.verified, .unverified])
        #expect(first.map(\.displayName) == [entry.displayName, catalogueName])
        #expect(counter.calls == 2)
        let second = try await discovery.refresh().models
        #expect(second == first)
        #expect(counter.calls == 2)

        try Self.changeModel(renamed, byte: 2, date: originalDate.addingTimeInterval(2))
        let afterChange = try await discovery.refresh().models
        #expect(afterChange.first(where: { $0.url == renamed })?.verification == .unverified)
        #expect(counter.calls == 3)
        // Change the length, returning to the old mtime. The length excludes it from catalogue verification.
        let handle = try FileHandle(forWritingTo: renamed)
        try handle.truncate(atOffset: UInt64(Fixture.modelBytes + 1))
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: originalDate.addingTimeInterval(2)], ofItemAtPath: renamed.path)
        let afterResize = try await discovery.refresh().models
        #expect(afterResize.first(where: { $0.url == renamed })?.bytes == Fixture.modelBytes + 1)
        #expect(counter.calls == 3)
    }

    @Test func cancelledHashDoesNotPublishAnInventory() async throws {
        let tree = try Fixture()
        defer { tree.cleanup() }
        let url = try tree.model(in: tree.external, name: "ggml-large.bin")
        let entry = try Self.catalogueEntry(for: url)
        let discovery = WhisperModelDiscovery(modelFolder: tree.installed, roots: [tree.external], catalogue: [entry]) { handle, shouldContinue in
            withUnsafeCurrentTask { $0?.cancel() }
            return try WhisperModelDownloader.sha256Hex(reading: handle, shouldContinue: shouldContinue)
        }
        let job = Task { try await discovery.refresh() }
        await #expect(throws: CancellationError.self) { try await job.value }
    }

    @Test func specializedModelsWithTheSameSizeAreRecognizedByTheirOwnHashes() async throws {
        let tree = try Fixture()
        defer { tree.cleanup() }
        let kotoba = try tree.model(in: tree.external, name: "ggml-kotoba-whisper-v2.0.bin", marker: 1)
        let distil = try tree.model(in: tree.external, name: "ggml-distil-large-v3.5.bin", marker: 2)
        let catalogue = try [distil, kotoba].map { try Self.catalogueEntry(for: $0, fileName: $0.lastPathComponent) }
        let discovery = WhisperModelDiscovery(modelFolder: tree.installed, roots: [tree.external], catalogue: catalogue)
        let models = try await discovery.refresh().models
        #expect(models.map(\.url) == [distil, kotoba])
        #expect(models.compactMap(\.entry) == catalogue)
        #expect(models.map(\.bytes) == [Fixture.modelBytes, Fixture.modelBytes])
    }

    @Test func skipsUnreadableMissingAndSymlinkedRoots() async throws {
        let tree = try Fixture()
        defer { tree.cleanup() }
        let good = try tree.model(in: tree.external, name: "ggml-good.bin")
        let unreadable = try tree.folder("unreadable")
        _ = try tree.model(in: unreadable, name: "ggml-inaccessible.bin")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: unreadable.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: unreadable.path) }
        let alias = tree.root.appendingPathComponent("redirected")
        let outside = try tree.folder("outside")
        _ = try tree.model(in: outside, name: "ggml-outside.bin")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: outside)
        let missing = tree.root.appendingPathComponent("absent")
        let discovery = WhisperModelDiscovery(modelFolder: tree.installed, roots: [unreadable, missing, alias, good, tree.external], catalogue: [])

        let inventory = try await discovery.refresh()
        #expect(inventory.models.map(\.url) == [good])
    }

    @Test func rememberedPathSurvivesAnotherScanAndFallsBackWhenGone() async throws {
        let tree = try Fixture()
        defer { tree.cleanup() }
        let first = try tree.model(in: tree.installed, name: "ggml-first.bin")
        let remembered = try tree.model(in: tree.external, name: "ggml-chosen.bin")
        let discovery = WhisperModelDiscovery(modelFolder: tree.installed, roots: [tree.external], catalogue: [])
        let inventory = try await discovery.refresh()
        #expect(inventory.selected(remembered: nil)?.url == first)
        #expect(inventory.selected(remembered: remembered)?.url == remembered)

        let reopened = WhisperModelDiscovery(modelFolder: tree.installed, roots: [tree.external], catalogue: [])
        let beforeRemoval = try await reopened.refresh()
        #expect(beforeRemoval.selected(remembered: remembered)?.url == remembered)
        try FileManager.default.removeItem(at: remembered)
        let afterRemoval = try await reopened.refresh()
        #expect(afterRemoval.selected(remembered: remembered)?.url == first)
        try FileManager.default.removeItem(at: first)
        let empty = try await reopened.refresh()
        #expect(empty.selected(remembered: remembered) == nil)
    }

    @MainActor @Test func startingWhileTheFoldersAreStillSearchedSaysSoInsteadOfAskingForAModel() async throws {
        let tree = try Fixture()
        defer { tree.cleanup() }
        _ = try tree.model(in: tree.installed, name: "ggml-first.bin")
        let state = TranscriptionState(defaults: MemoryDefaults(),
                                       discovery: WhisperModelDiscovery(modelFolder: tree.installed, roots: [], catalogue: []))
        #expect(state.whisperModelsProblem == FL("请先选择 Whisper 模型"))
        let refresh = state.refreshModels()
        #expect(state.whisperModelsProblem == FL("正在查找 Whisper 模型，请稍后再试"))
        await refresh.value
        #expect(state.whisperModelsProblem == nil)
    }

    @MainActor @Test func panelPersistsTheSelectedDiscoveredPathAndUpdatesItIfRemoved() async throws {
        let tree = try Fixture()
        defer { tree.cleanup() }
        let installed = try tree.model(in: tree.installed, name: "ggml-first.bin")
        let discovered = try tree.model(in: tree.external, name: "ggml-chosen.bin")
        let discovery = WhisperModelDiscovery(modelFolder: tree.installed, roots: [tree.external], catalogue: [])
        let defaults = MemoryDefaults()
        let first = TranscriptionState(defaults: defaults, discovery: discovery)
        await first.refreshModels().value
        #expect(first.availableModels.map(\.url) == [installed, discovered])
        #expect(first.model == installed)
        first.model = discovered
        #expect(defaults.string(forKey: TranscriptionState.Remembered.model) == discovered.path)

        let reopened = TranscriptionState(defaults: defaults, discovery: discovery)
        await reopened.refreshModels().value
        #expect(reopened.model == discovered)
        try FileManager.default.removeItem(at: discovered)
        await reopened.refreshModels().value
        #expect(reopened.model == installed)
        #expect(defaults.string(forKey: TranscriptionState.Remembered.model) == installed.path)
    }

    @Test func discoveredSpeechUsesSiblingVADThenManagedVADInPlace() async throws {
        let tree = try Fixture()
        defer { tree.cleanup() }
        let speech = try tree.model(in: tree.external, name: "ggml-speech.bin")
        let sibling = try tree.model(in: tree.external, name: "ggml-silero-v6.2.0.bin", bytes: 885_098)
        let managed = try tree.model(in: tree.installed, name: WhisperModelLayout.vadModelName, bytes: 885_098)
        let discovery = WhisperModelDiscovery(modelFolder: tree.installed, roots: [tree.external], catalogue: [])

        let first = try await discovery.refresh()
        #expect(first.models.map(\.url) == [speech])
        #expect(first.provisioning(selected: first.selected(remembered: nil)) == .ready(model: speech, vad: sibling))
        #expect(first.downloadRequirement()?.existingVAD == managed)
        try FileManager.default.removeItem(at: sibling)
        let second = try await discovery.refresh()
        #expect(second.provisioning(selected: second.selected(remembered: nil)) == .ready(model: speech, vad: managed))
        try FileManager.default.removeItem(at: managed)
        let third = try await discovery.refresh()
        #expect(third.provisioning(selected: third.selected(remembered: nil), offerVAD: false) == .ready(model: speech, vad: nil))
    }

    @Test func vadResolverSkipsBrokenFilesAndFollowsAllFourLocations() async throws {
        let tree = try Fixture()
        defer { tree.cleanup() }
        let firstOther = try tree.folder("first")
        let secondOther = try tree.folder("second")
        let resources = try tree.folder("Flayer.app/Contents/Resources")
        let bundleFolder = try tree.folder("Flayer.app/Contents/Resources/ModelData")
        #expect(ModelDataLocator.directory(environment: [:], resourceURL: resources) == bundleFolder)
        #expect(ModelDataLocator.directory(environment: [ModelDataLocator.environmentVariable: firstOther.path], resourceURL: resources) == firstOther)
        #expect(ModelDataLocator.bundledVAD(in: bundleFolder) == nil)
        // The bundled copy is used only when it is exactly the recorded file, so the fixture is the committed model.
        let bundle = bundleFolder.appendingPathComponent("ggml-silero-v5.1.2.bin")
        try FileManager.default.copyItem(at: ModelDataFileConsistencyTests.committedVAD, to: bundle)
        let speech = try tree.model(in: tree.external, name: "ggml-speech.bin")
        let badMagic = try tree.model(in: tree.external, name: "ggml-silero-v6.2.0.bin", magic: Data("bad!".utf8), bytes: 885_098)
        _ = try tree.model(in: tree.external, name: "ggml-silero-v5.1.2.bin", bytes: 16)
        let legacy = try tree.model(in: tree.external, name: "silero-vad-16k.bin", bytes: 885_098)
        let managed = try tree.model(in: tree.installed, name: "ggml-silero-v6.2.0.bin", bytes: 885_098)
        let first = try tree.model(in: firstOther, name: "ggml-silero-v5.1.2.bin", bytes: 885_098)
        let second = try tree.model(in: secondOther, name: "ggml-silero-v6.2.0.bin", bytes: 885_098)
        let roots = [tree.external, firstOther, secondOther]
        let resolver = WhisperVADResolver(managedFolder: tree.installed, discoveredFolders: roots, bundledFolder: bundleFolder)
        #expect(resolver.resolve(for: speech, selection: .file(badMagic)) == nil)
        #expect(resolver.resolve(for: speech) == legacy)
        try FileManager.default.removeItem(at: legacy)
        #expect(resolver.resolve(for: speech) == managed)
        try FileManager.default.removeItem(at: managed)
        #expect(resolver.resolve(for: speech) == second)
        try FileManager.default.removeItem(at: second)
        #expect(resolver.resolve(for: speech) == first)
        try FileManager.default.removeItem(at: first)
        #expect(resolver.resolve(for: speech) == bundle)

        let discovery = WhisperModelDiscovery(modelFolder: tree.installed, roots: roots, modelDataFolder: bundleFolder, catalogue: [])
        let inventory = try await discovery.refresh()
        #expect(inventory.provisioning(selected: inventory.models.first) == .ready(model: speech, vad: bundle))
        guard case .download(let firstRun) = inventory.provisioning(selected: nil) else { Issue.record("expected a speech model download"); return }
        #expect(firstRun.needsModel && !firstRun.needsVAD && firstRun.existingVAD == bundle)
        let v6 = try #require(inventory.availableAddOns.first(where: { $0.fileName == WhisperModelLayout.newestVADModelName }))
        let upgrade = try #require(inventory.downloadRequirement(forAddOn: v6))
        #expect(upgrade.needsVAD && !upgrade.needsModel)
        #expect(upgrade.consentEntries(for: nil) == [v6])
        #expect(upgrade.groupedChoices.map(\.group) == [.addOn])
        try FileManager.default.removeItem(at: bundle)
        #expect(resolver.resolve(for: speech) == nil)
        guard case .download(let missing) = inventory.provisioning(selected: inventory.models.first) else { Issue.record("expected a VAD download"); return }
        #expect(missing.needsVAD && !missing.needsModel)
    }

    @Test func addOnDownloadKeepsTheSelectedSpeechModelAsTheReadyModel() async throws {
        let tree = try Fixture()
        defer { tree.cleanup() }
        _ = try tree.model(in: tree.external, name: "ggml-first.bin")
        _ = try tree.model(in: tree.external, name: "ggml-second.bin", marker: 1)
        let discovery = WhisperModelDiscovery(modelFolder: tree.installed, roots: [tree.external], catalogue: [])
        let inventory = try await discovery.refresh()
        #expect(inventory.models.count == 2)
        let v6 = try #require(inventory.availableAddOns.first(where: { $0.fileName == WhisperModelLayout.newestVADModelName }))
        for model in inventory.models {
            let requirement = try #require(inventory.downloadRequirement(forAddOn: v6, selected: model.url))
            #expect(requirement.readyModel == model.url && !requirement.needsModel)
        }
        let unselected = try #require(inventory.downloadRequirement(forAddOn: v6))
        #expect(unselected.readyModel == inventory.models.first?.url)
        let vanished = tree.external.appendingPathComponent("ggml-gone.bin")
        let fallback = try #require(inventory.downloadRequirement(forAddOn: v6, selected: vanished))
        #expect(fallback.readyModel == inventory.models.first?.url)
    }

    @Test func explicitlyChosenFileDoesNotDiscoverOtherFilesInItsFolder() async throws {
        let tree = try Fixture()
        defer { tree.cleanup() }
        let chosen = try tree.model(in: tree.external, name: "handpicked.bin")
        _ = try tree.model(in: tree.external, name: "ggml-neighbour.bin")
        let discovery = WhisperModelDiscovery(modelFolder: tree.installed, roots: [], catalogue: [])
        let result = try await discovery.refresh(including: chosen)
        #expect(result.models.map(\.url) == [chosen])
        let normal = try await discovery.refresh()
        #expect(normal.models.isEmpty)
    }

    @Test func fixedRootsExcludeProtectedUserFolders() throws {
        let tree = try Fixture()
        defer { tree.cleanup() }
        let paths = WhisperModelDiscovery.knownRoots(home: tree.root).map(\.path)
        #expect(paths == [".watch-cli/models", ".cache/whisper.cpp", ".cache/whisper", "whisper.cpp/models"].map {
            tree.root.appendingPathComponent($0).path
        } + [tree.root.appendingPathComponent("Library/Caches/whisper").path])
    }

    @Test func discoveredFolderIsShownRelativeToTheHomeFolder() {
        let home = URL(fileURLWithPath: "/home/fixture", isDirectory: true)
        #expect(WhisperAvailableModel.displayPath(URL(fileURLWithPath: "/home/fixture/.watch-cli/models"), home: home) == "~/.watch-cli/models")
        #expect(WhisperAvailableModel.displayPath(URL(fileURLWithPath: "/home/fixture/.cache/whisper"), home: home) == "~/.cache/whisper")
        #expect(WhisperAvailableModel.displayPath(URL(fileURLWithPath: "/home/fixture"), home: home) == "~")
        #expect(WhisperAvailableModel.displayPath(URL(fileURLWithPath: "/home/fixture2/models"), home: home) == "/home/fixture2/models")
    }

    private static func catalogueEntry(for url: URL, fileName: String = "ggml-large.bin") throws -> WhisperModelEntry {
        WhisperModelEntry(id: fileName, kind: .speech, fileName: fileName, bytes: Fixture.modelBytes,
                          sha256: try WhisperModelDownloader.sha256Hex(of: url),
                          url: URL(string: "https://example.invalid/model")!, name: { "Catalogue model" }, hint: { "" })
    }

    private static func changeModel(_ url: URL, byte: UInt8, date: Date) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: 4)
        try handle.write(contentsOf: Data([byte]))
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    @MainActor
    private final class MemoryDefaults: TranscriptionStateDefaults {
        private var values: [String: Any] = [TranscriptionState.Remembered.mode: FlayerTranslationMode.bilingual.rawValue]

        func bool(forKey key: String) -> Bool { values[key] as? Bool ?? false }
        func string(forKey key: String) -> String? { values[key] as? String }
        func set(_ value: Any?, forKey key: String) { values[key] = value }
    }

    private final class DigestCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var calls: Int { lock.withLock { value } }

        func hash(_ handle: FileHandle, shouldContinue: () -> Bool) throws -> String {
            lock.withLock { value += 1 }
            return try WhisperModelDownloader.sha256Hex(reading: handle, shouldContinue: shouldContinue)
        }
    }

    private struct Fixture {
        static let modelBytes: Int64 = 1 << 20
        static let magic = Data([0x6c, 0x6d, 0x67, 0x67])
        let root: URL
        let installed: URL
        let external: URL

        init() throws {
            root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
            installed = root.appendingPathComponent("managed", isDirectory: true)
            external = root.appendingPathComponent("external", isDirectory: true)
            for url in [installed, external] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        }

        func folder(_ name: String) throws -> URL {
            let url = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }

        func model(in folder: URL, name: String, magic: Data = Fixture.magic, bytes: Int64 = Fixture.modelBytes,
                   marker: UInt8 = 0) throws -> URL {
            let url = folder.appendingPathComponent(name)
            try (magic + Data([marker])).write(to: url)
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.truncate(atOffset: UInt64(bytes))
            return url
        }

        func cleanup() { try? FileManager.default.removeItem(at: root) }
    }
}
