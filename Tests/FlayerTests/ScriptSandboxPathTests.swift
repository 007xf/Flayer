import Foundation
import Testing
@testable import Flayer

@Suite("Extension sandbox read paths")
struct ScriptSandboxPathTests {
    private func makeWorker(root: URL) throws -> (ScriptWorker, URL, URL) {
        let config = root.appendingPathComponent("config", isDirectory: true)
        let scripts = root.appendingPathComponent("scripts", isDirectory: true)
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        let info = ScriptExtensionInfo(id: "t.js", scriptURL: scripts.appendingPathComponent("t.js"), type: .generic, format: .javaScript)
        let worker = ScriptWorker(info: info, extensionRoot: root, configFolder: config, scriptFolder: scripts, sandbox: ScriptSandbox())
        return (worker, config, scripts)
    }

    @Test func siblingFolderWithTheSamePrefixIsNotReadable() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-sandbox-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (worker, config, scripts) = try makeWorker(root: root)
        // No extension on the name, so only the folder rule can allow it.
        let inside = scripts.appendingPathComponent("data")
        let sibling = root.appendingPathComponent("scripts2", isDirectory: true).appendingPathComponent("data")
        let siblingOfConfig = root.appendingPathComponent("config-old", isDirectory: true).appendingPathComponent("data")
        #expect(worker.isReadAllowed(inside))
        #expect(worker.isReadAllowed(worker.extensionDataFolder.appendingPathComponent("data")))
        #expect(!worker.isReadAllowed(config.appendingPathComponent("data")))
        #expect(worker.isReadAllowed(scripts))
        #expect(!worker.isReadAllowed(sibling))
        #expect(!worker.isReadAllowed(siblingOfConfig))
    }

    @Test func symbolicLinkOutOfTheFolderIsNotReadable() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-sandbox-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (worker, _, scripts) = try makeWorker(root: root)
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: outside.appendingPathComponent("secret"))
        let link = scripts.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        #expect(!worker.isReadAllowed(link.appendingPathComponent("secret")))
    }
}
