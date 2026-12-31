import Foundation
import Testing
@testable import Flayer

final class PanSaveVault: VodPanSouTokenStoring, @unchecked Sendable {
    func read(for endpoint: VodPanSouEndpoint) throws -> VodPanSouToken? { nil }
    func set(_ token: VodPanSouToken?, for endpoint: VodPanSouEndpoint) throws {}
    func remove(_ rejected: VodPanSouToken, for endpoint: VodPanSouEndpoint) throws {}
}
/// A search service with two shares. It says of every link what `state` says.
struct PanSaveTransport: VodPanSouTransporting {
    var state = "ok"
    var extractionCode: String?
    func exchange(_ request: URLRequest, limit: Int) async throws -> VodPanSouReply {
        let codeField = extractionCode.map { #","password":"\#($0)""# } ?? ""
        let rows = ["one", "two"].map { #"{"url":"https://pan.quark.cn/s/\#($0)","note":"晴空物语 \#($0)"\#(codeField)}"# }
        let checks = ["one", "two"].map { #"{"disk_type":"quark","url":"https://pan.quark.cn/s/\#($0)","state":"\#(state)","expires_at":1750000900000}"# }
        let body = switch request.url?.lastPathComponent {
        case "health": #"{"status":"ok","auth_enabled":false}"#
        case "search": #"{"code":0,"data":{"total":2,"merged_by_type":{"quark":[\#(rows.joined(separator: ","))]}}}"#
        default: #"{"results":[\#(checks.joined(separator: ","))]}"#
        }
        return .init(status: 200, data: Data(body.utf8))
    }
}

/// A place where the code under test waits until the test lets it go on.
@MainActor final class PanSaveGate<Value: Sendable> {
    private var waiting: [CheckedContinuation<Value, Never>] = []
    private var arrivals: [CheckedContinuation<Void, Never>] = []
    private(set) var count = 0

    func wait() async -> Value {
        count += 1
        return await withCheckedContinuation { next in
            waiting.append(next)
            arrivals.forEach { $0.resume() }
            arrivals = []
        }
    }
    /// Returns once somebody waits here.
    func reached() async {
        guard waiting.isEmpty else { return }
        await withCheckedContinuation { arrivals.append($0) }
    }
    /// Lets the one that has waited longest go on.
    func open(_ value: Value) { waiting.removeFirst().resume(returning: value) }
}

/// A QuarkFS that answers what a test sets, and counts what it was asked.
@MainActor final class PanSaveServiceFake: QuarkFSSaveServing {
    enum Call: Equatable { case status, folders(String, Int), inspect(String?), create(String), refresh, save }
    nonisolated let isInstalled: Bool
    var calls: [Call] = []
    var saved: [VodPanSouSaveRequest] = []
    var createIDs: [UUID] = []
    init(isInstalled: Bool = true) { self.isInstalled = isInstalled }

    var onStatus: () async throws -> QuarkFSSaveStatus = { .panFixture() }
    var onInspect: (VodPanSouShare) async throws -> QuarkFSShareInspection = { _ in .panFixture() }
    var onFolders: (String, Int) async throws -> QuarkFSFolderPage = { .panFixture(parent: $0, page: $1) }
    var onCreate: (String, VodPanSouDestination) async throws -> VodPanSouDestination = { name, parent in
        try .init(accountID: parent.accountID, folderID: "new", folderPath: parent.pathPrefix + name)
    }
    var onSave: (VodPanSouSaveRequest) async throws -> VodPanSouSavedShare = { .panFixture(in: $0.destination, ["01.mkv"]) }

    func status() async throws -> QuarkFSSaveStatus { calls.append(.status); return try await onStatus() }
    func inspect(_ share: VodPanSouShare, accountID: String) async throws -> QuarkFSShareInspection {
        calls.append(.inspect(share.extractionCode)); return try await onInspect(share)
    }
    func folders(in parentID: String, accountID: String, page: Int) async throws -> QuarkFSFolderPage {
        calls.append(.folders(parentID, page)); return try await onFolders(parentID, page)
    }
    func createFolder(_ name: String, in parent: VodPanSouDestination, id: UUID) async throws -> VodPanSouDestination {
        calls.append(.create(name)); createIDs.append(id); return try await onCreate(name, parent)
    }
    func refreshCache() async throws -> QuarkFSDirectoryRefresh { calls.append(.refresh); return .init(dirCacheRefreshed: true, webdavRunning: true) }
    func save(_ request: VodPanSouSaveRequest) async throws -> VodPanSouSavedShare {
        calls.append(.save); saved.append(request); return try await onSave(request)
    }
    var saves: Int { saved.count }
}

extension QuarkFSSaveStatus {
    static func panFixture(signedIn: Bool = true, unreadable: Bool? = nil, account: String? = "account-1", connected: Bool = true) -> Self {
        .init(signedIn: signedIn, credentialUnavailable: unreadable, accountId: account, totalBytes: 1 << 40, usedBytes: 1 << 39,
              freeBytes: 1 << 39, webdavRunning: connected, appVersion: "2.1.0")
    }
}
extension QuarkFSShareInspection {
    static func panFixture(title: String? = "晴空物语", items: Int = 3, fileCount: Int = 12, reason: String? = nil, size: Int64 = 5_000, truncated: Bool = false,
                           free: Int64 = 9_000, enough: Bool? = true) -> Self {
        .init(accountId: "account-1", title: title, topLevelItemCount: items, saveable: reason == nil, notSaveableReason: reason, fileCount: fileCount,
              folderCount: 1, totalSizeBytes: size, skippedItemCount: 0, truncated: truncated, freeBytes: free, hasEnoughSpace: enough)
    }
}
extension QuarkFSFolderPage {
    static func panFixture(parent: String, page: Int, names: [String] = [], skipped: Int = 0, more: Bool = false, account: String = "account-1") -> Self {
        .init(accountId: account, parentFolderId: parent, folders: names.map { .init(folderId: "id-" + $0, name: $0) },
              skippedFolderCount: skipped, page: page, hasMore: more)
    }
}
extension VodPanSouSavedShare {
    /// Files below `folder`; a name that ends in `.mkv` is a video of 1000 bytes.
    static func panFixture(in folder: VodPanSouDestination, _ files: [String], skipped: Int = 0, listing: Listing = .complete,
                           refreshed: Bool = true) -> Self {
        .init(accountID: folder.accountID, destinationFolderID: folder.folderID,
              items: files.map { .init(path: folder.pathPrefix + $0, sizeBytes: 1_000, isVideo: $0.hasSuffix(".mkv")) },
              skippedItems: skipped, listing: listing, directoryRefreshed: refreshed)
    }
}

/// The WebDAV server and the player, reduced to what the opening of a saved video touches. `steps` is the order of events.
@MainActor final class PanPlaybackFake {
    enum Step: Equatable { case close, released, pause(Duration), refresh, list(String), open([String], Int) }
    var steps: [Step] = []
    var base = URL(string: "http://127.0.0.1:9001/quark/") // l10n-ignore
    var isConnected = true
    var hasDriveFileOpen = false
    var generation: UInt64 = 7
    var refreshes: [Result<QuarkFSDirectoryRefresh, any Error>] = []
    /// One answer for each look; the last one stays.
    var listings: [[NetworkShareEntry]?] = []
    var onPause: (Duration) async throws -> Void = { _ in }

    var hooks: VodPanSouPlaybackHooks {
        .init(base: { self.base }, isConnected: { self.isConnected }, hasDriveFileOpen: { self.hasDriveFileOpen },
              openingMark: { let now = self.generation; return { self.generation == now } },
              close: { self.steps.append(.close); self.hasDriveFileOpen = false; self.generation += 1 },
              released: { self.steps.append(.released) },
              pause: { self.steps.append(.pause($0)); try await self.onPause($0) },
              refresh: {
                  self.steps.append(.refresh)
                  return try self.refreshes.isEmpty ? .init(dirCacheRefreshed: true, webdavRunning: true) : self.refreshes.removeFirst().get()
              },
              list: { url in
                  self.steps.append(.list(url.absoluteString))
                  return self.listings.count > 1 ? self.listings.removeFirst() : self.listings.first ?? []
              },
              open: { entries, index in
                  self.steps.append(.open(entries.map(\.url.absoluteString), index))
                  self.generation += 1
              })
    }
    var opened: (urls: [String], index: Int)? {
        for case .open(let urls, let index) in steps { return (urls, index) }
        return nil
    }
    var looks: Int { steps.filter { if case .list = $0 { true } else { false } }.count }

    /// An entry of the server's listing at an address below the root, as the server spells it.
    func entry(_ address: String, size: Int64? = 1_000) -> NetworkShareEntry {
        let url = URL(string: base!.absoluteString + address)!
        return .init(url: url, name: url.lastPathComponent, kind: .media, size: size, modified: nil)
    }
}
