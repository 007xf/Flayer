import Foundation
import Testing
@testable import Flayer

private final class ConnectionVault: VodPanSouTokenStoring, @unchecked Sendable {
    func read(for endpoint: VodPanSouEndpoint) throws -> VodPanSouToken? { nil }
    func set(_ token: VodPanSouToken?, for endpoint: VodPanSouEndpoint) throws {}
    func remove(_ rejected: VodPanSouToken, for endpoint: VodPanSouEndpoint) throws {}
}

/// Answers `health` at once and records every path asked, in order.
private final class RecordingPan: VodPanSouTransporting, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    var paths: [String] { lock.withLock { recorded } }
    func exchange(_ request: URLRequest, limit: Int) async throws -> VodPanSouReply {
        lock.withLock { recorded.append(request.url?.path ?? "") }
        return .init(status: 200, data: Data(#"{"status":"ok","auth_enabled":false}"#.utf8))
    }
}

/// A vault that holds one login and can be told to fail a read or a write.
private final class FlakyVault: VodPanSouTokenStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var token: VodPanSouToken?
    private var failingRead = false
    private var failingSet = false
    init(_ token: VodPanSouToken? = nil) { self.token = token }
    func fail(read: Bool? = nil, set: Bool? = nil) {
        lock.withLock { if let read { failingRead = read }; if let set { failingSet = set } }
    }
    func read(for endpoint: VodPanSouEndpoint) throws -> VodPanSouToken? {
        try lock.withLock { if failingRead { throw VodPanSouError.credentialUnavailable }; return token }
    }
    func set(_ token: VodPanSouToken?, for endpoint: VodPanSouEndpoint) throws {
        try lock.withLock { if failingSet { throw VodPanSouError.credentialUnavailable }; self.token = token }
    }
    func remove(_ rejected: VodPanSouToken, for endpoint: VodPanSouEndpoint) throws {}
}

/// The service cannot be reached.
private struct DownPan: VodPanSouTransporting {
    func exchange(_ request: URLRequest, limit: Int) async throws -> VodPanSouReply { throw URLError(.notConnectedToInternet) }
}

/// Holds the first health answer until released, so a late answer can come back after the address changed.
private actor HeldHealth: VodPanSouTransporting {
    private var waiter: CheckedContinuation<VodPanSouReply, Never>?
    private var arrived = false
    func exchange(_ request: URLRequest, limit: Int) async throws -> VodPanSouReply {
        arrived = true
        return await withCheckedContinuation { waiter = $0 }
    }
    var hasArrived: Bool { arrived }
    func release() {
        waiter?.resume(returning: .init(status: 200, data: Data(#"{"status":"ok","auth_enabled":true}"#.utf8)))
        waiter = nil
    }
}

/// vod-detail 11.2 items 28 and 29, and the rules of the shared connection (vod-settings 8.3): one client per key, results of an old key dropped.
@MainActor
@Suite("The shared PanSou connection")
struct VodPanSouConnectionTests {
    private func store(_ folder: URL, enabled: Bool = true, endpoint: String? = "https://pan-a.invalid/") throws -> FlayerPreferencesStore {
        let p = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("prefs.json"))
        p.value.vodEnabled = true
        try p.setVodFeature(.panSou, enabled: true)
        if let endpoint { try p.setVodPanSouEndpoint(endpoint) }
        if !enabled { try p.setVodFeature(.panSou, enabled: false) }
        return p
    }

    private func folder() throws -> URL { try ArtworkTestSupport.scratchFolder("vod-pansou-connection") }

    @Test func connectionReusesOneClient() throws {
        let d = try folder()
        defer { try? FileManager.default.removeItem(at: d) }
        let p = try store(d)
        let connection = VodPanSouConnection(preferences: { p }, vault: ConnectionVault(), transport: RecordingPan())
        let first = try connection.client()
        #expect(try connection.client() === first)
        try p.setVodPanSouEndpoint("https://pan-b.invalid/")
        let second = try connection.client()
        #expect(second !== first)
        #expect(try connection.client() === second)
        // Back to the first address: a new client, not the revoked one.
        try p.setVodPanSouEndpoint("https://pan-a.invalid/")
        let third = try connection.client()
        #expect(third !== first && third !== second)
        try p.setVodFeature(.panSou, enabled: false)
        #expect(throws: VodPanSouError.disabled) { _ = try connection.client() }
        try p.setVodFeature(.panSou, enabled: true)
        let fourth = try connection.client()
        #expect(fourth !== third)
    }

    private struct NoWriter: VodPanSouAuthorizedWriter {
        func save(_ request: VodPanSouSaveRequest) async throws -> VodPanSouSavedShare { throw VodPanSouError.unsupportedWrite }
    }

    /// The writer belongs to the connection, so every client it opens can save, also after the address changed.
    @Test func everyClientGetsTheWriter() async throws {
        let d = try folder()
        defer { try? FileManager.default.removeItem(at: d) }
        let p = try store(d)
        let connection = VodPanSouConnection(preferences: { p }, vault: ConnectionVault(), transport: RecordingPan(), writer: NoWriter())
        #expect(try await connection.client().transferCapability() == .explicitConfirmation)
        try p.setVodPanSouEndpoint("https://pan-b.invalid/")
        #expect(try await connection.client().transferCapability() == .explicitConfirmation)
        let without = VodPanSouConnection(preferences: { p }, vault: ConnectionVault(), transport: RecordingPan())
        #expect(try await without.client().transferCapability() == .readOnly)
    }

    @Test func aMissingAddressAndAClosedSwitchAreRefused() throws {
        let d = try folder()
        defer { try? FileManager.default.removeItem(at: d) }
        let none = try store(d, endpoint: nil)
        let c1 = VodPanSouConnection(preferences: { none }, vault: ConnectionVault(), transport: RecordingPan())
        #expect(throws: VodPanSouError.invalidEndpoint) { _ = try c1.client() }
        let off = try store(d, enabled: false)
        let c2 = VodPanSouConnection(preferences: { off }, vault: ConnectionVault(), transport: RecordingPan())
        #expect(throws: VodPanSouError.disabled) { _ = try c2.client() }
    }

    @Test func searchRunsHealthFirst() async throws {
        let d = try folder()
        defer { try? FileManager.default.removeItem(at: d) }
        let p = try store(d)
        let transport = RecordingPan()
        let connection = VodPanSouConnection(preferences: { p }, vault: ConnectionVault(), transport: transport)
        #expect(connection.health == nil)
        await connection.test()
        #expect(connection.health == VodPanSouHealth(authenticationEnabled: false) && connection.lastError == nil && connection.phase == .idle)
        _ = try? await connection.client().search(title: "时轨之门")  // l10n-ignore
        let paths = transport.paths
        #expect(paths.first?.hasSuffix("/api/health") == true)
        #expect(paths.dropFirst().first?.hasSuffix("/api/search") == true)
    }

    @Test func aLateAnswerForAnOldAddressIsDropped() async throws {
        let d = try folder()
        defer { try? FileManager.default.removeItem(at: d) }
        let p = try store(d)
        let held = HeldHealth()
        let connection = VodPanSouConnection(preferences: { p }, vault: ConnectionVault(), transport: held)
        let running = Task { await connection.test() }
        while !(await held.hasArrived) { await Task.yield() }
        #expect(connection.phase == .testing)
        try p.setVodPanSouEndpoint("https://pan-b.invalid/")
        await held.release()
        await running.value
        #expect(connection.health == nil, "the answer belongs to the old address")
        #expect(connection.phase == .idle && connection.lastError == nil)
    }

    @Test func theAnswerOfOneAddressIsNotShownForAnother() async throws {
        let d = try folder()
        defer { try? FileManager.default.removeItem(at: d) }
        let p = try store(d)
        let connection = VodPanSouConnection(preferences: { p }, vault: ConnectionVault(), transport: RecordingPan())
        await connection.test()
        #expect(connection.health != nil)
        try p.setVodPanSouEndpoint("https://pan-b.invalid/")
        #expect(connection.health == nil)
        try p.setVodFeature(.panSou, enabled: false)
        try p.setVodFeature(.panSou, enabled: true)
        try p.setVodPanSouEndpoint("https://pan-a.invalid/")
        #expect(connection.health == nil, "the first answer does not come back with the first address")
    }

    @Test func aSessionBuildsNoConnectionUntilItIsAsked() throws {
        let d = try folder()
        defer { try? FileManager.default.removeItem(at: d) }
        let p = try store(d)
        let lib = MediaLibrary(databaseURL: d.appendingPathComponent("library.sqlite"), drives: RemoteDriveRegistry())
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                    playlist: PlaylistStore(fileURL: d.appendingPathComponent("list.json")), library: lib)
        let session = FlayerSession(controller: c)
        session.attachedPreferences = p
        #expect(session.vodPanSou === session.vodPanSou)
        #expect(!session.hasVodLoaded)
    }

    /// Asking for the client looks for no QuarkFS: only a call of the writer does.
    @Test func aSessionGivesItsClientTheWriter() async throws {
        let d = try folder()
        defer { try? FileManager.default.removeItem(at: d) }
        let p = try store(d)
        let lib = MediaLibrary(databaseURL: d.appendingPathComponent("library.sqlite"), drives: RemoteDriveRegistry())
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                    playlist: PlaylistStore(fileURL: d.appendingPathComponent("list.json")), library: lib)
        let session = FlayerSession(controller: c)
        session.attachedPreferences = p
        #expect(try await session.vodPanSou.client().transferCapability() == .explicitConfirmation)
        withExtendedLifetime(p) {}
    }

    // MARK: the sign-in state after a failure (vod-settings 8.4: the page shows what the client says, and says why it cannot)

    private func savedLogin() -> (token: VodPanSouToken, expiresAt: Date) {
        let expiry = Int64(Date().timeIntervalSince1970) + 3600
        return (VodPanSouToken(bearer: "stored-token", expiresAt: expiry), Date(timeIntervalSince1970: Double(expiry)))
    }

    @Test func aSignOutThatCouldNotClearTheSavedLoginShowsSignedOutAndTheError() async throws {
        let d = try folder()
        defer { try? FileManager.default.removeItem(at: d) }
        let p = try store(d)
        let login = savedLogin()
        let vault = FlakyVault(login.token)
        let connection = VodPanSouConnection(preferences: { p }, vault: vault, transport: RecordingPan())
        await connection.refreshAuthState()
        #expect(connection.authState == .signedIn(expiresAt: login.expiresAt))
        vault.fail(set: true)
        await #expect(throws: VodPanSouError.credentialUnavailable) { try await connection.signOut() }
        #expect(connection.authState == .signedOut, "the client is already signed out locally; the page must not keep saying signed in")
        #expect(connection.lastError == .credentialUnavailable && connection.phase == .idle)
    }

    @Test func aFailedHealthCheckStillShowsTheLocalSignInState() async throws {
        let d = try folder()
        defer { try? FileManager.default.removeItem(at: d) }
        let p = try store(d)
        let login = savedLogin()
        let connection = VodPanSouConnection(preferences: { p }, vault: FlakyVault(login.token), transport: DownPan())
        await connection.test()
        #expect(connection.health == nil && connection.lastError != nil)
        #expect(connection.authState == .signedIn(expiresAt: login.expiresAt), "the snapshot is local; the service being down does not change it")
    }

    @Test func aFailedReadOfTheLocalStateShowsItsErrorAndAGoodReadTakesItBack() async throws {
        let d = try folder()
        defer { try? FileManager.default.removeItem(at: d) }
        let p = try store(d)
        let login = savedLogin()
        let vault = FlakyVault(login.token)
        let connection = VodPanSouConnection(preferences: { p }, vault: vault, transport: RecordingPan())
        vault.fail(read: true)
        await connection.refreshAuthState()
        #expect(connection.authState == nil)
        #expect(connection.lastError == .credentialUnavailable, "unknown is not shown silently")
        vault.fail(read: false)
        await connection.refreshAuthState()
        #expect(connection.authState == .signedIn(expiresAt: login.expiresAt))
        #expect(connection.lastError == nil, "the error of the failed read goes with it")
    }

    @Test func aFailedReadDoesNotReplaceTheErrorOfAnAction() async throws {
        let d = try folder()
        defer { try? FileManager.default.removeItem(at: d) }
        let p = try store(d)
        let vault = FlakyVault(savedLogin().token)
        vault.fail(read: true)
        let connection = VodPanSouConnection(preferences: { p }, vault: vault, transport: DownPan())
        await connection.test()
        #expect(connection.authState == nil)
        #expect(connection.lastError != nil && connection.lastError != .credentialUnavailable, "the health failure stays the one shown")
    }

    @Test func noErrorIsShownForAClosedSwitchOrAMissingAddress() async throws {
        let d = try folder()
        defer { try? FileManager.default.removeItem(at: d) }
        let other = d.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        for p in [try store(d, enabled: false), try store(other, endpoint: nil)] {
            let connection = VodPanSouConnection(preferences: { p }, vault: FlakyVault(savedLogin().token), transport: RecordingPan())
            await connection.refreshAuthState()
            #expect(connection.authState == nil && connection.lastError == nil)
        }
    }
}
