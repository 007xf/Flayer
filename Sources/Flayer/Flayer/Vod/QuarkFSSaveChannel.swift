import Foundation

// The answers keep the field names of the channel; `docs/save-share-channel.md` in QuarkFS explains them.

struct QuarkFSSaveStatus: Decodable, Sendable, Equatable {
    let signedIn: Bool
    /// True when QuarkFS is signed in and may not read its Keychain item. The account and the sizes are missing then.
    let credentialUnavailable: Bool?
    let accountId: String?
    let totalBytes: Int64?
    let usedBytes: Int64?
    let freeBytes: Int64?
    let webdavRunning: Bool
    let appVersion: String
}
struct QuarkFSFolderPage: Decodable, Sendable, Equatable, VodPanSouRedacted {
    struct Folder: Decodable, Sendable, Equatable, VodPanSouRedacted { let folderId: String; let name: String }
    let accountId: String
    let parentFolderId: String
    /// May be empty although `hasMore` is true.
    let folders: [Folder]
    let skippedFolderCount: Int
    let page: Int
    let hasMore: Bool
}
struct QuarkFSShareInspection: Decodable, Sendable, Equatable, VodPanSouRedacted {
    let accountId: String
    let title: String?
    let topLevelItemCount: Int
    let saveable: Bool
    /// A raw value of `QuarkFSSaveRefusal.Share`, or one of a later QuarkFS.
    let notSaveableReason: String?
    /// The counts and the size are the least there is when `truncated`.
    let fileCount: Int
    let folderCount: Int
    let totalSizeBytes: Int64
    let skippedItemCount: Int
    let truncated: Bool
    let freeBytes: Int64
    /// Nil when it cannot be told.
    let hasEnoughSpace: Bool?
}
struct QuarkFSDirectoryRefresh: Decodable, Sendable, Equatable { let dirCacheRefreshed: Bool; let webdavRunning: Bool }

/// What the views need of the save entry. `save` comes from `VodPanSouAuthorizedWriter` and is called by the client alone.
protocol QuarkFSSaveServing: VodPanSouAuthorizedWriter {
    /// Whether there is a QuarkFS on this Mac. Neither starts it nor connects to it.
    var isInstalled: Bool { get }
    func status() async throws -> QuarkFSSaveStatus
    func folders(in parentID: String, accountID: String, page: Int) async throws -> QuarkFSFolderPage
    func inspect(_ share: VodPanSouShare, accountID: String) async throws -> QuarkFSShareInspection
    func createFolder(_ name: String, in parent: VodPanSouDestination, id: UUID) async throws -> VodPanSouDestination
    func refreshCache() async throws -> QuarkFSDirectoryRefresh
}

/// The save entry of QuarkFS. Every call looks for the entry again and opens a connection of its own.
/// A write is sent once. Only after QuarkFS refused the token, which it does before anything else, the same ticket is sent a second time.
struct QuarkFSSaveChannel: QuarkFSSaveServing {
    enum Operation: String, CaseIterable, Sendable {
        case status, listFolders = "list_folders", inspectShare = "inspect_share"
        case createFolder = "create_folder", saveShare = "save_share", refreshCache = "refresh_cache"
        var writes: Bool { self == .createFolder || self == .saveShare }
        /// What QuarkFS allows itself, and ten seconds more.
        var timeLimit: TimeInterval {
            switch self {
            case .status: 25
            case .listFolders, .createFolder: 30
            case .inspectShare: 40
            case .saveShare: 160
            case .refreshCache: 15
            }
        }
    }
    let discovery: QuarkFSSaveDiscovery
    var timeLimit: @Sendable (Operation) -> TimeInterval = \.timeLimit

    var isInstalled: Bool { discovery.isInstalled }

    func status() async throws -> QuarkFSSaveStatus { try await call(.status) }

    /// The folders directly below `parentID`; the root of the drive is `0`. Pages count from 1.
    func folders(in parentID: String, accountID: String, page: Int) async throws -> QuarkFSFolderPage {
        try await call(.listFolders, ["parentFolderId": parentID, "expectedAccountId": accountID, "page": page])
    }

    func inspect(_ share: VodPanSouShare, accountID: String) async throws -> QuarkFSShareInspection {
        var params: [String: Any] = ["shareUrl": share.url.absoluteString, "expectedAccountId": accountID]
        params["passcode"] = share.extractionCode
        return try await call(.inspectShare, params)
    }

    /// Only for a click of the user, with a new `id` for each click. A folder that exists already is the answer as well.
    func createFolder(_ name: String, in parent: VodPanSouDestination, id: UUID) async throws -> VodPanSouDestination {
        let made: CreatedFolder = try await call(.createFolder, [
            "idempotencyKey": id.uuidString, "expectedAccountId": parent.accountID, "parentFolderId": parent.folderID,
            "parentFolderPath": parent.folderPath, "name": name.trimmingCharacters(in: .whitespacesAndNewlines),
        ])
        guard made.accountId.utf8.elementsEqual(parent.accountID.utf8), made.parentFolderId.utf8.elementsEqual(parent.folderID.utf8),
              made.folderPath.utf8.elementsEqual((parent.pathPrefix + made.name).utf8), !made.name.utf8.contains(47),
              let folder = try? VodPanSouDestination(accountID: made.accountId, folderID: made.folderId, folderPath: made.folderPath) else {
            throw QuarkFSSaveError.outcomeUnknown
        }
        return folder
    }

    /// The caller compares account, folder and paths with what the user confirmed.
    func save(_ request: VodPanSouSaveRequest) async throws -> VodPanSouSavedShare {
        var params: [String: Any] = [
            "idempotencyKey": request.id.uuidString, "expectedAccountId": request.destination.accountID, "shareUrl": request.share.url.absoluteString,
            "destinationFolderId": request.destination.folderID, "destinationFolderPath": request.destination.folderPath,
        ]
        params["passcode"] = request.share.extractionCode
        params["expectedTopLevelItemCount"] = request.expectedTopLevelItems
        let saved: SavedShare = try await call(.saveShare, params)
        return .init(accountID: saved.accountId, destinationFolderID: saved.destinationFolderId,
                     items: saved.savedItems.map { .init(path: $0.path, sizeBytes: $0.sizeBytes, isVideo: $0.isVideo) },
                     skippedItems: saved.skippedItemCount, listing: saved.listing, directoryRefreshed: saved.dirCacheRefreshed)
    }

    /// Changes nothing in the drive, and its failure says nothing about a save.
    func refreshCache() async throws -> QuarkFSDirectoryRefresh { try await call(.refreshCache) }

    private struct CreatedFolder: Decodable { let accountId, parentFolderId, folderId, name, folderPath: String }
    private struct SavedShare: Decodable {
        struct Item: Decodable { let path: String; let sizeBytes: Int64; let isVideo: Bool }
        let accountId: String
        let destinationFolderId: String
        let savedItems: [Item]
        let skippedItemCount: Int
        let listing: VodPanSouSavedShare.Listing
        let dirCacheRefreshed: Bool
    }
    private struct Answer<Content: Decodable>: Decodable {
        let protocolVersion: Int
        let requestId: String
        let ok: Bool
        let result: Content?
        let error: Refusal?
    }
    private struct Refusal: Decodable {
        let kind: String
        let field: String?
        let reason: String?
        let requiredBytes: Int64?
        let freeBytes: Int64?
        let retryAfterSeconds: Int?
        let httpStatus: Int?
        let providerCode: Int?

        /// Nil for `outcome_unknown` and for any kind this version does not know.
        var meaning: QuarkFSSaveError? {
            switch kind {
            case "entry_disabled": .unavailable(.disabled)
            case "version_not_supported": .unavailable(.versionNotSupported)
            case "unauthorized": .unavailable(.enabledUnavailable)
            case "invalid_request": .refused(.invalidRequest(field: field))
            case "not_signed_in": .refused(.notSignedIn)
            case "account_mismatch": .refused(.accountChanged)
            case "link_invalid": .refused(.linkInvalid)
            case "passcode_required": .refused(.passcodeRequired)
            case "passcode_wrong": .refused(.passcodeWrong)
            case "no_space": .refused(.noSpace(requiredBytes: requiredBytes, freeBytes: freeBytes))
            case "destination_missing": .refused(.destinationMissing(reason.flatMap(QuarkFSSaveRefusal.Destination.init)))
            case "share_not_saveable": .refused(.shareNotSaveable(reason.flatMap(QuarkFSSaveRefusal.Share.init)))
            case "rate_limited": .refused(.rateLimited(retryAfterSeconds: retryAfterSeconds))
            case "busy": .refused(.busy(retryAfterSeconds: retryAfterSeconds))
            case "unknown_cause": .refused(.unknownCause(reason.flatMap(QuarkFSSaveRefusal.Unknown.init), httpStatus: httpStatus, providerCode: providerCode))
            default: nil
            }
        }
    }

    private func call<Content: Decodable>(_ operation: Operation, _ params: [String: Any] = [:]) async throws -> Content {
        do { return try await ask(operation, params, asksAgain: true) }
        // A write that was sent is waited for in spite of a cancel, so this one was not sent.
        catch is CancellationError where operation.writes { throw QuarkFSSaveError.notSent }
    }

    private func ask<Content: Decodable>(_ operation: Operation, _ params: [String: Any], asksAgain: Bool) async throws -> Content {
        let endpoint = try await discovery.find()
        try Task.checkCancellation()
        let id = UUID().uuidString, unusable = operation.writes ? QuarkFSSaveError.outcomeUnknown : .noAnswer
        let request = try JSONSerialization.data(withJSONObject: [
            "protocolVersion": QuarkFSSaveDiscovery.protocolVersion, "requestId": id, "token": endpoint.token, "op": operation.rawValue, "params": params,
        ])
        let bytes: Data
        do {
            bytes = try await QuarkFSSaveSocket.exchange(request, at: endpoint.socketPath, within: timeLimit(operation), keepsWaiting: operation.writes) {
                discovery.accepts(peer: $0, for: endpoint)
            }
        } catch {
            if !operation.writes { try Task.checkCancellation() }
            if case QuarkFSSaveSocket.Failure.notSent = error { throw QuarkFSSaveError.notSent }
            throw unusable
        }
        // The decoder lets broken text pass in a field that nobody reads.
        guard String(data: bytes, encoding: .utf8) != nil, let answer = try? JSONDecoder().decode(Answer<Content>.self, from: bytes),
              answer.protocolVersion == QuarkFSSaveDiscovery.protocolVersion else { throw unusable }
        if answer.ok {
            guard answer.requestId == id, let result = answer.result else { throw unusable }
            return result
        }
        // QuarkFS turns a connection away with one of these two before it has read the ID of the request.
        guard let refusal = answer.error,
              answer.requestId == id || (answer.requestId.isEmpty && ["busy", "invalid_request"].contains(refusal.kind)) else { throw unusable }
        if refusal.kind == "unauthorized", asksAgain { return try await ask(operation, params, asksAgain: false) }
        throw refusal.meaning ?? unusable
    }
}
