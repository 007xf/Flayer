import Foundation
import Testing
@testable import Flayer

@Suite struct LocalBoundaryRoundTests {
    private func directory() throws -> URL {
        let u = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("flayer-local-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return u
    }

    @MainActor @Test func portableSettingsKeepDeviceStateAndDoNotChangeSource() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let disk = root.appendingPathComponent("prefs"), file = root.appendingPathComponent("out.json")
        let store = FlayerPreferencesStore(fileURL: disk, mediaServerTokens: MemoryMediaServerTokenStore([:]), endMediaServerSession: { _, _, _ in })
        store.value.httpProxy = "http://proxy.example.invalid:8888"
        store.value.iccProfilePath = "/Fixture/Monitor.icc"
        store.value.handoffLocalWatchFolder = "/Fixture/Incoming"
        store.value.handoffSkipConfirmation = true
        store.value.seekStepShort = 9
        store.value.audio.outputDeviceUID = "fixture-device-uid"
        let prior = store.value
        try store.export(to: file)
        #expect(store.value == prior)
        let exported = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        #expect(FlayerPreferences.nonportableKeys.allSatisfy { exported[$0] == nil })
        #expect(exported["seekStepShort"] as? Double == 9)
        #expect((exported["audio"] as? [String: Any])?["outputDeviceUID"] == nil)
        #expect(try FileManager.default.attributesOfItem(atPath: disk.path)[.posixPermissions] as? Int == 0o600)
        #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
        try Data(#"{"seekStepShort":12,"iccProfilePath":"/Fixture/Foreign.icc","handoffSkipConfirmation":false}"#.utf8).write(to: file)
        try store.importFile(file)
        #expect(store.value.seekStepShort == 12 && store.value.iccProfilePath == prior.iccProfilePath)
        #expect(store.value.audio.outputDeviceUID == prior.audio.outputDeviceUID)
        #expect(store.value.httpProxy == prior.httpProxy && store.value.handoffSkipConfirmation == prior.handoffSkipConfirmation)
    }

    @MainActor @Test func localSocketForwardsOneOrdinaryFileAndKernelLockIsExclusive() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let first = InstanceCoordinator(base: root), second = InstanceCoordinator(base: root)
        defer { second.release(); first.release() }
        var received: [URL] = []
        first.openHandler = { received = $0.directItems }
        #expect(first.acquire(singleInstance: true))
        #expect(!second.acquire(singleInstance: true))
        let movie = root.appendingPathComponent("one.mp4")
        try Data().write(to: movie)
        let input = CLIParser.parse(arguments: ["one.mp4"], currentDirectory: root.path)
        try #require(InstanceCoordinator.permitsForwarded(input) && !input.files.isEmpty)
        try #require(second.forwardToRunningInstance(arguments: ["one.mp4"], directory: root.path, urls: [movie]))
        for _ in 0..<100 where received.isEmpty { try await Task.sleep(nanoseconds: 5_000_000) }
        #expect(received.map { $0.standardizedFileURL.path } == [movie.standardizedFileURL.path])
        #expect(try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent("open.sock").path)[.posixPermissions] as? Int == 0o600)
        first.release(); #expect(second.acquire(singleInstance: true))
    }

    @MainActor @Test func localForwardingPermitsMediaButRequiresFreshLocalInputForPrivileges() {
        #expect(InstanceCoordinator.permitsForwarded(LaunchOptions()))
        var o = LaunchOptions(); o.fromClipboard = true
        #expect(!InstanceCoordinator.permitsForwarded(o))
        o = LaunchOptions(); o.camera = true
        #expect(!InstanceCoordinator.permitsForwarded(o))
    }

    @Test func extensionHasItsOwnStoreAndSafeFileRoundtrip() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let scripts = root.appendingPathComponent("scripts"), config = root.appendingPathComponent("settings")
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        func worker(_ id: String) -> ScriptWorker {
            .init(info: .init(id: id, scriptURL: scripts.appendingPathComponent("example.js"), type: .generic, format: .javaScript), extensionRoot: root, configFolder: config, scriptFolder: scripts, sandbox: .init())
        }
        let a = worker("group/a"), b = worker("group_a")
        #expect(a.extensionDataFolder != b.extensionDataFolder)
        #expect(a.createFolder("out"))
        let f = a.openFile("out/note.txt", writable: true); try #require(f != 0)
        #expect(a.writeFileData(f, data: Data("note".utf8)) == 4)
        #expect(a.fileLength(f) == 4 && a.seekFile(f, offset: 0, from: 1) == 4); a.closeFile(f)
        #expect(a.fileExists("out/note.txt") && !b.fileExists("out/note.txt"))
        #expect(a.saveString(key: "k", value: "v"))
        #expect(worker("group/a").loadString(key: "k") == "v")
        #expect(b.loadString(key: "k") == "")
        #expect(a.cookieString() == "")
    }

    @Test func commonCompressionRoundTripsAcrossMultipleBuffersAndHonorsTheBudget() throws {
        let source = Data((0..<(192 * 1024)).map { UInt8(truncatingIfNeeded: $0) })
        let packed = try #require(ScriptDataUtils.deflateRaw(source))
        #expect(ScriptDataUtils.inflateRaw(packed, maximumBytes: source.count) == source)
        #expect(ScriptDataUtils.inflateRaw(packed, maximumBytes: source.count - 1) == nil)
    }

    @Test func scriptRegularExpressionFormsAndMediaCommands() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let script = root.appendingPathComponent("test.js")
        try Data("function Plain(){return HostRegExpParse('m12','m([0-9]+)');} function WithArray(){var a=[]; return HostRegExpParse('ab12cd','[0-9]+',a) && a[0].first==='12';}".utf8).write(to: script)
        let w = ScriptWorker(info: .init(id: "test", scriptURL: script, type: .generic, format: .javaScript), extensionRoot: root, configFolder: root.appendingPathComponent("config"), scriptFolder: root, sandbox: .init())
        try w.load(); defer { w.unload() }
        #expect(w.callString("Plain") == "12"); #expect(w.callBool("WithArray") == true)
        #expect(ScriptWorker.allowedCommand(CommandID.playPause.rawValue) == CommandID.playPause.rawValue)
        #expect(ScriptWorker.allowedCommand("volume=0.25") == "volume=0.25")
    }
}
