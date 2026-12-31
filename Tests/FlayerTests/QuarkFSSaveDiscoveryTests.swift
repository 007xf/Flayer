import Darwin
import Foundation
import Testing
@testable import Flayer

/// Which state the save entry of QuarkFS is in, told from files, the process table and the bundle; no socket is opened here.
@Suite("QuarkFS save entry: discovery", .serialized, .timeLimit(.minutes(1))) struct QuarkFSSaveDiscoveryTests {
    static let wholeWait = 12

    private func obstacle(_ world: SaveEntryWorld) async -> QuarkFSSaveObstacle? {
        do { _ = try await world.discovery.find(); return nil }
        catch QuarkFSSaveError.unavailable(let obstacle) { return obstacle }
        catch { Issue.record("unexpected \(error)"); return nil }
    }

    @Test func anEntryThatIsOnGivesSocketAndToken() async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        try world.turnOn()
        let endpoint = try await world.discovery.find()
        #expect(endpoint.socketPath == world.socketPath && endpoint.token == SaveEntryWorld.token)
        #expect(world.pauses == 0)
        #expect(!String(describing: endpoint).contains(SaveEntryWorld.token) && !String(reflecting: endpoint).contains(SaveEntryWorld.token))
        var dumped = ""
        dump(endpoint, to: &dumped)
        #expect(!dumped.contains(SaveEntryWorld.token))
    }

    @Test func theAppLooksInTheFolderOfQuarkFS() {
        #expect(QuarkFSSaveDiscovery.system.runtimeFolder.path.hasSuffix("/Library/Application Support/com.holmes.QuarkFS/Runtime"))
    }

    @Test func theWholeWaitIsTheThreeSecondsOfTheContract() {
        #expect(QuarkFSSaveDiscovery.pauseLength * Self.wholeWait == .seconds(3))
    }

    @Test func unknownFieldsAndMoreVersionsDoNotMatter() async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        try world.turnOn()
        try world.writeRecord(["supportedProtocolVersions": [1, 2], "later": ["a": 1]])
        try world.writeCredential(["later": true])
        #expect(await obstacle(world) == nil)
    }

    // MARK: Without a live record

    @Test func aCopyCountsWhenItIsRegisteredOrRuns() throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        #expect(!world.discovery.isInstalled)
        let app = try world.makeApp(versions: nil)
        world.install(app)
        #expect(world.discovery.isInstalled, "whatever its version: the row says what to do")
        world.install(nil)
        world.run(app)
        #expect(world.discovery.isInstalled)
    }

    @Test func nothingInstalledAndNothingRunning() async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        #expect(await obstacle(world) == .notInstalled)
        #expect(world.pauses == 0)
    }

    @Test(arguments: [(nil, QuarkFSSaveObstacle.tooOld), ([2], .versionNotSupported), ([1], .notRunning), ([1, 2], .notRunning), ("1", .tooOld)] as [(Any?, QuarkFSSaveObstacle)])
    func installedButNotRunning(versions: Any?, expected: QuarkFSSaveObstacle) async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        world.install(try world.makeApp(versions: versions))
        try world.writeRecord()  // left over from a crash: its process is gone
        try world.writeCredential()
        #expect(await obstacle(world) == expected)
        #expect(world.pauses == 0)
    }

    @Test func aRunningQuarkFSWithoutARecordIsWaitedForAndThenNeedsARestart() async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        let app = try world.makeApp()
        world.install(app); world.run(app)
        #expect(await obstacle(world) == .restartRequired)
        #expect(world.pauses == Self.wholeWait)
    }

    @Test func aRecordThatAppearsWhileWaitingIsUsed() async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        let app = try world.makeApp()
        world.install(app); world.run(app)
        world.whenPausing { if $0 == 3 { try? world.turnOn() } }
        #expect(await obstacle(world) == nil)
        #expect(world.pauses == 3)
    }

    /// The copy that runs decides, not the one Launch Services would open.
    @Test(arguments: [(nil, QuarkFSSaveObstacle.tooOld), ([2], .versionNotSupported)] as [([Int]?, QuarkFSSaveObstacle)])
    func theRunningCopyTellsItsVersion(versions: [Int]?, expected: QuarkFSSaveObstacle) async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        world.install(try world.makeApp("Newer"))
        world.run(try world.makeApp("Older", versions: versions))
        #expect(await obstacle(world) == expected)
        #expect(world.pauses == 0)
    }

    @Test func aRunningCopyWithoutAnInstalledOneCounts() async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        world.run(try world.makeApp(versions: nil))
        #expect(await obstacle(world) == .tooOld)
    }

    // MARK: From the live record

    @Test func anEntryThatIsOffIsNotWaitedForAndItsCredentialIsNotNeeded() async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        let app = try world.makeApp()
        world.install(app); world.run(app)
        try world.writeOffRecord()
        #expect(await obstacle(world) == .disabled)
        #expect(world.pauses == 0)
    }

    @Test(arguments: ["socket_path_too_long", "start_failed", "something_new"])
    func anEntryThatCouldNotStartIsNotCalledOff(reason: String) async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        let app = try world.makeApp()
        world.install(app); world.run(app)
        try world.writeOffRecord(reason: reason)
        #expect(await obstacle(world) == .enabledUnavailable)
        #expect(world.pauses == 0)
    }

    @Test func aStartingEntryIsWaitedFor() async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        let app = try world.makeApp()
        world.install(app); world.run(app)
        try world.writeOffRecord(reason: "starting")
        world.whenPausing { if $0 == 2 { try? world.turnOn() } }
        #expect(await obstacle(world) == nil)
        #expect(world.pauses == 2)
    }

    @Test func anEntryThatNeverFinishesStartingIsUnavailable() async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        let app = try world.makeApp()
        world.install(app); world.run(app)
        try world.writeOffRecord(reason: "starting")
        #expect(await obstacle(world) == .enabledUnavailable)
        #expect(world.pauses == Self.wholeWait)
    }

    @Test func aLiveRecordWithoutOurVersionIsNotSupported() async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        try world.turnOn()
        try world.writeRecord(["supportedProtocolVersions": [2, 3]])
        #expect(await obstacle(world) == .versionNotSupported)
    }

    // MARK: What is not believed

    /// A record that fails any check counts as absent. QuarkFS runs and is new enough, so the answer is the one for a missing record.
    @Test(arguments: ["schemaVersion": 2, "pid": 1, "startSeconds": 5, "startMicroseconds": 5, "enabled": "yes",
                      "supportedProtocolVersions": "1"] as [String: any Sendable])
    func aRecordOfAnotherProcessOrShapeIsIgnored(field: String, value: any Sendable) async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        try world.turnOn()
        try world.writeRecord([field: value])
        #expect(await obstacle(world) == .restartRequired)
    }

    @Test func aRecordOfADeadOrForeignProcessIsIgnored() async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        try world.turnOn()
        let app = try world.makeApp()
        world.run(app, zombie: true)
        #expect(await obstacle(world) == .restartRequired)
        world.run(try world.makeApp("Other", id: "com.example.other"))
        #expect(await obstacle(world) == .restartRequired)
    }

    enum Tampering: CaseIterable, Sendable { case symlink, hardLink, groupReadable, tooLarge, directory, pipe }

    private func tamper(_ how: Tampering, with file: URL) throws {
        let files = FileManager.default, aside = file.deletingLastPathComponent().appendingPathComponent("aside")
        switch how {
        case .symlink:
            try files.moveItem(at: file, to: aside)
            try files.createSymbolicLink(at: file, withDestinationURL: aside)
        case .hardLink: try files.linkItem(at: file, to: aside)
        case .groupReadable: try files.setAttributes([.posixPermissions: 0o640], ofItemAtPath: file.path)
        case .tooLarge:
            let handle = try FileHandle(forWritingTo: file)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(repeating: 0x20, count: 16_384))
            try handle.close()
        case .directory:
            try files.removeItem(at: file)
            try files.createDirectory(at: file, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        case .pipe:
            try files.removeItem(at: file)
            #expect(mkfifo(file.path, 0o600) == 0)
        }
    }

    @Test(arguments: Tampering.allCases) func aRecordThatIsNotAPrivateFileIsIgnored(how: Tampering) async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        try world.turnOn()
        try tamper(how, with: world.record)
        #expect(await obstacle(world) == .restartRequired)
    }

    @Test(arguments: Tampering.allCases) func aCredentialThatIsNotAPrivateFileIsNotUsed(how: Tampering) async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        try world.turnOn()
        try tamper(how, with: world.credential)
        #expect(await obstacle(world) == .enabledUnavailable)
        #expect(world.pauses == Self.wholeWait)
    }

    @Test func aWrongModeIsNeverRepaired() async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        try world.turnOn()
        try world.writeCredential(mode: 0o644)
        _ = await obstacle(world)
        try world.writeRecord(mode: 0o644)
        _ = await obstacle(world)
        for file in [world.record, world.credential] {
            #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o644)
        }
    }

    @Test(arguments: ["pid": 1, "startSeconds": 5, "startMicroseconds": 5, "schemaVersion": 2, "token": "short",
                      "token ": String(repeating: "a", count: 42) + "="] as [String: any Sendable])
    func aCredentialOfAnotherLaunchOrShapeIsNotUsed(field: String, value: any Sendable) async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        try world.turnOn()
        try world.writeCredential([field.trimmingCharacters(in: .whitespaces): value])
        #expect(await obstacle(world) == .enabledUnavailable)
    }

    @Test(arguments: ["socketName", "credentialName"]) func otherFileNamesAreRefused(field: String) async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        try world.turnOn()
        try world.writeRecord([field: "../elsewhere"])
        #expect(await obstacle(world) == .enabledUnavailable)
    }

    @Test func theSocketMustBeAPrivateSocket() async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        try world.turnOn(socketFile: false)
        #expect(await obstacle(world) == .enabledUnavailable)
        try Data().write(to: URL(fileURLWithPath: world.socketPath))
        #expect(chmod(world.socketPath, 0o600) == 0)
        #expect(await obstacle(world) == .enabledUnavailable)
        #expect(unlink(world.socketPath) == 0)
        try world.bindSocketFile(mode: 0o660)
        #expect(await obstacle(world) == .enabledUnavailable)
        #expect(chmod(world.socketPath, 0o600) == 0)
        #expect(await obstacle(world) == nil)
        let other = world.socketPath + "2"
        #expect(rename(world.socketPath, other) == 0 && symlink(other, world.socketPath) == 0)
        #expect(await obstacle(world) == .enabledUnavailable, "a link to a private socket is not one")
    }

    /// Process 1 is never QuarkFS, whatever the record and the process table say.
    @Test func aRecordOfProcessOneIsIgnored() async throws {
        let world = try SaveEntryWorld(pid: 1); defer { world.remove() }
        try world.turnOn()
        #expect(await obstacle(world) == .restartRequired)
    }

    /// Switched off between the read of the record and that of the credential: the next look says so.
    @Test func anEntryTurnedOffWhileLookingIsReportedAsOff() async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        try world.turnOn()
        try FileManager.default.removeItem(at: world.credential)
        world.whenPausing { if $0 == 1 { try? world.writeOffRecord() } }
        #expect(await obstacle(world) == .disabled)
        #expect(world.pauses == 1)
    }

    @Test func onlyTheProcessOfTheRecordPassesThePeerCheck() async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        try world.turnOn()
        let discovery = world.discovery, endpoint = try await discovery.find()
        #expect(discovery.accepts(peer: world.pid, for: endpoint))
        #expect(!discovery.accepts(peer: world.pid + 1, for: endpoint))
        world.run(try world.makeApp(), start: (SaveEntryWorld.start.seconds + 1, 0))
        #expect(!discovery.accepts(peer: world.pid, for: endpoint))
        world.stopRunning()
        #expect(!discovery.accepts(peer: world.pid, for: endpoint))
    }
}
