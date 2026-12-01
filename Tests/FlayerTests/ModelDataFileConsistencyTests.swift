import CryptoKit
import Foundation
import Testing
@testable import Flayer

/// The bundled VAD model ties four places together: the name, size and SHA-256 the code looks for (ModelDataLocator), the download catalogue
/// entry of the same file (WhisperModelCatalog.vad), the record in third_party/model-data/index.json, and the folder the packaging script copies
/// it to (scripts/package-flayer.py copies each record's `file` to Resources/ModelData/<last component of `dest`>).
@Suite("Model data file")
struct ModelDataFileConsistencyTests {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private static var dataFolder: URL { root.appendingPathComponent("third_party/model-data", isDirectory: true) }
    static var committedVAD: URL { dataFolder.appendingPathComponent(ModelDataLocator.bundledVADFileName) }

    private func records() throws -> [[String: Any]] {
        let data = try Data(contentsOf: Self.dataFolder.appendingPathComponent("index.json"))
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try #require(object["files"] as? [[String: Any]])
    }

    private static func sha256(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    @Test func theLocatorTheCatalogueAndTheRecordNameTheSameFile() throws {
        let files = try records()
        #expect(files.count == 1, "one model file in 0.3.1")
        let entry = try #require(files.first)
        #expect(entry["file"] as? String == ModelDataLocator.bundledVADFileName)
        #expect((entry["bytes"] as? Int).map(Int64.init) == ModelDataLocator.bundledVADBytes)
        #expect(entry["sha256"] as? String == ModelDataLocator.bundledVADSHA256)
        #expect(WhisperModelCatalog.vad.fileName == ModelDataLocator.bundledVADFileName)
        #expect(WhisperModelCatalog.vad.bytes == ModelDataLocator.bundledVADBytes)
        #expect(WhisperModelCatalog.vad.sha256 == ModelDataLocator.bundledVADSHA256)
        let data = try Data(contentsOf: Self.committedVAD)
        #expect(Int64(data.count) == ModelDataLocator.bundledVADBytes && Self.sha256(data) == ModelDataLocator.bundledVADSHA256,
                "the committed file is the recorded one")
    }

    @Test func thePackagerCopiesItIntoTheFolderTheLocatorReads() throws {
        let entry = try #require(try records().first)
        let dest = try #require(entry["dest"] as? String)
        #expect(dest == ModelDataLocator.bundleFolderName + "/" + ModelDataLocator.bundledVADFileName)
        // Wiring check (text level): the packaging script and its record checks name the same folder.
        let records = try String(contentsOf: Self.root.appendingPathComponent("scripts/flayer_release_records.py"), encoding: .utf8)
        #expect(records.contains("MODEL_DATA_FOLDER = \"\(ModelDataLocator.bundleFolderName)\""))
        let script = try String(contentsOf: Self.root.appendingPathComponent("scripts/package-flayer.py"), encoding: .utf8)
        #expect(script.contains("resources / release_records.MODEL_DATA_FOLDER / pathlib.Path(entry['dest']).name"))
    }

    // MARK: resolution with an injected bundle folder

    private struct Tree {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("model-data-" + UUID().uuidString)
        var managed: URL { root.appendingPathComponent("Models", isDirectory: true) }
        var bundle: URL { root.appendingPathComponent("Flayer.app/Contents/Resources/ModelData", isDirectory: true) }
        var speech: URL { managed.appendingPathComponent("ggml-small-q5_1.bin") }

        init() throws {
            for folder in [managed, bundle] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
            // A speech model stand-in: ggml magic, 1 MiB.
            try (Data([0x6c, 0x6d, 0x67, 0x67]) + Data(count: (1 << 20) - 4)).write(to: speech)
        }

        func bundled(_ data: Data) throws -> URL {
            let url = bundle.appendingPathComponent(ModelDataLocator.bundledVADFileName)
            try data.write(to: url)
            return url
        }

        var resolver: WhisperVADResolver { WhisperVADResolver(managedFolder: managed, discoveredFolders: [], bundledFolder: bundle) }

        func decision() -> WhisperProvisioningDecision {
            let resolver = resolver
            return WhisperProvisioning.decide(folder: managed, files: WhisperProvisioning.files(in: managed), chosen: speech,
                                              resolveVAD: { resolver.resolve(for: $0) })
        }

        func cleanup() { try? FileManager.default.removeItem(at: root) }
    }

    @Test func theBundledCopyIsFoundAndNoVADDownloadIsAsked() throws {
        let tree = try Tree()
        defer { tree.cleanup() }
        guard case .download(let before) = tree.decision() else { Issue.record("without a bundled copy the run must ask for the VAD model"); return }
        #expect(before.needsVAD && !before.needsModel)
        let bundled = try tree.bundled(try Data(contentsOf: Self.committedVAD))
        #expect(ModelDataLocator.bundledVAD(in: tree.bundle) == bundled)
        #expect(tree.resolver.resolve(for: tree.speech) == bundled)
        #expect(tree.decision() == .ready(model: tree.speech, vad: bundled))
        let manual = WhisperProvisioning.manualRequirement(folder: tree.managed, files: WhisperProvisioning.files(in: tree.managed),
                                                           existingVAD: tree.resolver.resolve(for: nil))
        #expect(manual?.needsVAD == false && manual?.existingVAD == bundled)
    }

    @Test(arguments: ["changed byte", "truncated", "extended"])
    func aDamagedBundledCopyIsNotUsedAndTheDownloadIsOfferedInstead(_ damage: String) throws {
        let tree = try Tree()
        defer { tree.cleanup() }
        var data = try Data(contentsOf: Self.committedVAD)
        switch damage {
        case "changed byte": data[data.count / 2] ^= 0xff
        case "truncated": data.removeLast()
        default: data.append(0)
        }
        _ = try tree.bundled(data)
        #expect(ModelDataLocator.bundledVAD(in: tree.bundle) == nil)
        #expect(tree.resolver.resolve(for: tree.speech) == nil)
        guard case .download(let requirement) = tree.decision() else { Issue.record("a damaged bundled copy must not satisfy the run"); return }
        #expect(requirement.needsVAD && requirement.existingVAD == nil)
    }

    @Test func aDamagedBundledCopyGivesWayToAValidModelInTheModelsFolder() throws {
        let tree = try Tree()
        defer { tree.cleanup() }
        var data = try Data(contentsOf: Self.committedVAD)
        data[100] ^= 0x01
        _ = try tree.bundled(data)
        let installed = tree.managed.appendingPathComponent(WhisperModelLayout.newestVADModelName)
        try (Data([0x6c, 0x6d, 0x67, 0x67]) + Data(count: 885_094)).write(to: installed)
        #expect(tree.resolver.resolve(for: tree.speech) == installed)
        #expect(tree.decision() == .ready(model: tree.speech, vad: installed))
    }
}
