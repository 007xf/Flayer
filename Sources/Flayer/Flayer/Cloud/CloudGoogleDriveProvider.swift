import Foundation
import os

struct CloudGooglePickResult: Equatable, Sendable {
    /// Number of distinct videos returned by this selection, including videos selected before.
    let addedCount: Int
    let needsDirectFilePick: Bool

    var message: String? {
        needsDirectFilePick ? FL("请在 Google Drive 中直接选择视频文件") : nil
    }
}

/// Metadata can be read with a newly granted token before replacing an existing account's Keychain item.
struct CloudPreparedGooglePick: Sendable {
    fileprivate let accountKey: String
    fileprivate let items: [CloudPickedItem]
    fileprivate let context: CloudPickedItemsStore.WriteContext
    fileprivate let needsDirectFilePick: Bool
}

/// Google Drive's root is the local selection made with `drive.file`. The rest of the drive is never listed.
final class CloudGoogleDriveProvider: RemoteDriveProvider, RemoteDrivePlaybackCredentialRecovering {
    static let officialAPI = URL(string: "https://www.googleapis.com/drive/v3")!
    private static let folderMIME = "application/vnd.google-apps.folder"
    private static let shortcutMIME = "application/vnd.google-apps.shortcut"
    private static let maximumPickedVideos = 100_000
    private static let fileFields = "id,name,mimeType,size,md5Checksum,modifiedTime,videoMediaMetadata,shortcutDetails"

    private let address: CloudDriveAddress
    private let client: CloudHTTPClient
    private let items: CloudPickedItemsStore
    private let apiBase: URL
    private let allowsPickedFolderChildren: Bool
    private let needsSignIn: @Sendable () -> Bool
    private let signInAgain: @Sendable () async throws -> Void
    private let invalidated = OSAllocatedUnfairLock(initialState: false)
    let displayName: String

    init(accountKey: String, displayName: String, client: CloudHTTPClient, items: CloudPickedItemsStore,
         apiBase: URL = CloudGoogleDriveProvider.officialAPI, allowsPickedFolderChildren: Bool = true,
         needsSignIn: @escaping @Sendable () -> Bool = { false },
         signInAgain: @escaping @Sendable () async throws -> Void = {}) {
        address = CloudDriveAddress(service: .googleDrive, accountKey: accountKey)
        self.displayName = displayName
        self.client = client
        self.items = items
        self.apiBase = apiBase
        self.allowsPickedFolderChildren = allowsPickedFolderChildren
        self.needsSignIn = needsSignIn
        self.signInAgain = signInAgain
    }

    var id: String { address.driveID }
    var rootFolder: RemoteDriveFolder { address.rootFolder }
    var requiresRequestAuthorization: Bool { true }

    var availability: RemoteDriveAvailability {
        if invalidated.withLock({ $0 }) { return .hidden }
        if needsSignIn() || tokenManager?.recordedNeedsSignIn == true {
            return .needsAttention(CloudError.signInIssue(for: .googleDrive))
        }
        return .ready
    }

    func invalidate() { invalidated.withLock { $0 = true } }

    func ownership(of url: URL) -> Int? {
        address.owns(url) && !invalidated.withLock { $0 } ? 1 : nil
    }

    func list(_ folder: RemoteDriveFolder) async throws -> [NetworkShareEntry] {
        try checkAvailable()
        guard folder.url == rootFolder.url, folder.itemID == nil else { return [] }
        do {
            let picked = try await items.snapshot(accountKey: address.accountKey)
            try checkAvailable()
            // A cheap chronological sort preserves ties and gives Finder's adaptive natural sort useful
            // runs (particularly same-name or date-correlated selections). Both execute outside the store's actor.
            return NetworkShareBrowser.sorted(CloudPickedItem.inSelectionOrder(picked).map { item in
                var entry = NetworkShareEntry(url: address.url(itemID: item.fileID, name: item.name), name: item.name,
                                              kind: .media, size: item.size, modified: nil)
                entry.itemID = item.fileID
                entry.etag = item.version
                return entry
            })
        } catch let error as FlayerError {
            throw error
        } catch {
            throw CloudError(.invalidResponse, service: .googleDrive).driveError
        }
    }

    func listIfReady(_ folder: RemoteDriveFolder) async -> [NetworkShareEntry]? { try? await list(folder) }

    func listForScan(_ folder: RemoteDriveFolder, options: RemoteDriveScanOptions = .init()) async throws -> RemoteDriveScanListing {
        try Task.checkCancellation()
        guard availability == .ready else {
            throw RemoteDriveScanError(reason: .signInNeeded)
        }
        guard folder.url == rootFolder.url, folder.itemID == nil else {
            return RemoteDriveScanListing(entries: [])
        }
        do {
            let picked = try await items.snapshot(accountKey: address.accountKey)
            try Task.checkCancellation()
            guard availability == .ready else {
                throw RemoteDriveScanError(reason: .signInNeeded)
            }
            let rows = NetworkShareBrowser.sorted(CloudPickedItem.inSelectionOrder(picked).map { item in
                var entry = NetworkShareEntry(url: address.url(itemID: item.fileID, name: item.name), name: item.name,
                                              kind: .media, size: item.size, modified: nil)
                entry.itemID = item.fileID
                entry.etag = item.version
                return entry
            })
            return RemoteDriveScanListing(entries: rows)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as RemoteDriveScanError {
            throw error
        } catch let error as CloudError {
            throw error.scanError
        } catch {
            throw RemoteDriveScanError(reason: .unreadable)
        }
    }

    func stableSource(for entry: NetworkShareEntry) -> MediaSource { address.stableSource(for: entry) }

    func playbackSource(for entry: NetworkShareEntry) async throws -> MediaSource {
        try checkAvailable()
        guard entry.kind == .media, let itemID = address.itemID(of: entry.url), Self.isFileID(itemID) else {
            throw CloudError(.notFound, service: .googleDrive).driveError
        }
        return stableSource(for: entry)
    }

    func resolve(_ source: MediaSource) async throws -> MediaSource {
        try checkAvailable()
        guard let itemID = address.itemID(of: source.url), Self.isFileID(itemID) else {
            throw CloudError(.notFound, service: .googleDrive).driveError
        }
        do {
            let token = try await client.tokens.accessToken()
            try checkAvailable()
            var playable = source
            playable.url = mediaURL(fileID: itemID)
            playable.driveID = nil
            playable.userAgent = nil
            playable.referer = nil
            playable.audioURL = nil
            playable.headers = ["Authorization": try bearer(token)]
            return playable
        } catch let error as CloudError {
            throw error.driveError
        }
    }

    // A same-file media request can receive 401 before our local clock considers its token expired.
    // accessToken(replacing:) coalesces concurrent failures and leaves an already-rotated token alone.
    func recoverCredential(for stable: MediaSource, requestURL: URL, rejectedAuthorization: String) async throws {
        try checkAvailable()
        let prefix = "Bearer "
        guard let itemID = address.itemID(of: stable.url), Self.isFileID(itemID),
              requestURL == mediaURL(fileID: itemID), rejectedAuthorization.hasPrefix(prefix),
              rejectedAuthorization.count > prefix.count else {
            throw CloudError(.redirectRefused, service: .googleDrive).driveError
        }
        do {
            _ = try await client.tokens.accessToken(replacing: String(rejectedAuthorization.dropFirst(prefix.count)))
            try checkAvailable()
        } catch let error as CloudError {
            throw error.driveError
        }
    }

    func resolveIfReady(_ source: MediaSource) async -> MediaSource? { try? await resolve(source) }

    func reauthorize(_ resolved: MediaSource, for stable: MediaSource) throws -> MediaSource {
        try checkAvailable()
        guard let itemID = address.itemID(of: stable.url), Self.isFileID(itemID) else {
            throw CloudError(.notFound, service: .googleDrive).driveError
        }
        var authorized = resolved
        authorized.audioURL = nil
        if RemoteCacheRouting.isCacheAddress(resolved.url) {
            // The byte-cache listener must never receive the upstream credentials. Its own transport authorizes each read.
            authorized.headers = [:]
            authorized.userAgent = nil
            authorized.referer = nil
            return authorized
        }
        guard resolved.url == mediaURL(fileID: itemID) else {
            throw CloudError(.redirectRefused, service: .googleDrive).driveError
        }
        // A synchronous request guard can read the last issued token while the asynchronous resolver refreshes it.
        // An authenticated same-file 401 triggers bounded async recovery, even before local expiry.
        let value = try bearer(tokenManager?.latestAccessToken)
        authorized.headers = ["Authorization": value]
        authorized.userAgent = nil
        authorized.referer = nil
        return authorized
    }

    func version(of source: MediaSource) async throws -> RemoteDriveVersion? {
        try checkAvailable()
        guard let itemID = address.itemID(of: source.url), Self.isFileID(itemID) else { return nil }
        do {
            let file = try await metadata(for: itemID)
            try checkAvailable()
            return RemoteDriveVersion(size: file.size, etag: file.version)
        } catch let error as CloudError {
            throw error.driveError
        }
    }

    func downloadSubtitle(_ entry: NetworkShareEntry) async throws -> URL {
        throw CloudError(.notFound, service: .googleDrive).driveError
    }

    func issue(for error: FlayerError) -> RemoteDriveIssue? {
        if case .needsAttention(let issue) = availability { return issue }
        return CloudError.driveIssue(for: error, service: .googleDrive)
    }

    func performIssueAction(_ actionID: String) async throws {
        guard actionID == CloudError.signInActionID, !invalidated.withLock({ $0 }) else { return }
        try await signInAgain()
    }

    func preparePickedFiles(_ fileIDs: [String]) async throws -> CloudPreparedGooglePick {
        try checkAvailable()
        let context = await items.writeContext()
        var accepted: [String: CloudPickedItem] = [:]
        // A Picker selection can contain several shortcuts to the same video. Keep this cache within one grant.
        var metadataCache: [String: File] = [:]
        var expandedFolders = Set<String>()
        var needsDirectFilePick = false
        for fileID in Set(fileIDs).sorted() {
            let file = try await resolvedMetadata(for: fileID, cache: &metadataCache)
            if file.mimeType == Self.folderMIME {
                guard expandedFolders.insert(file.id).inserted else { continue }
                let children = try await childrenOfPickedFolder(file.id)
                needsDirectFilePick = needsDirectFilePick || children.isEmpty
                for child in children { accepted[child.id] = child.picked(accountKey: address.accountKey, at: client.clock.now()) }
            } else if file.isVideo {
                accepted[file.id] = file.picked(accountKey: address.accountKey, at: client.clock.now())
            }
            guard accepted.count <= Self.maximumPickedVideos else { throw CloudError(.tooLarge, service: .googleDrive) }
        }
        try checkAvailable()
        return CloudPreparedGooglePick(accountKey: address.accountKey, items: Array(accepted.values), context: context,
                                       needsDirectFilePick: needsDirectFilePick)
    }

    func savePickedFiles(_ prepared: CloudPreparedGooglePick) async throws -> CloudGooglePickResult {
        try checkAvailable()
        guard prepared.accountKey == address.accountKey else { throw CloudError(.notFound, service: .googleDrive) }
        let count = try await items.save(prepared.items, accountKey: address.accountKey, context: prepared.context)
        return CloudGooglePickResult(addedCount: count, needsDirectFilePick: prepared.needsDirectFilePick)
    }

    func recordPickedFiles(_ fileIDs: [String]) async throws -> CloudGooglePickResult {
        try await savePickedFiles(preparePickedFiles(fileIDs))
    }

    // UNVERIFIED: needs a live account
    // An account may not expose its `user` with drive.file. The account store supplies a numbered label when this is unavailable.
    static func accountIdentity(client: CloudHTTPClient, apiBase: URL = officialAPI) async throws
        -> (accountID: String?, displayName: String?, email: String?) {
        struct Answer: Decodable {
            struct User: Decodable {
                let permissionId: String?
                let displayName: String?
                let emailAddress: String?
            }
            let user: User?
        }
        let url = endpoint(apiBase: apiBase, path: ["about"], query: [("fields", "user")])
        let answer = try await client.json(Answer.self, CloudRequest(url: url))
        return (answer.user?.permissionId, answer.user?.displayName, answer.user?.emailAddress)
    }

    private var tokenManager: CloudTokenManager? { client.tokens as? CloudTokenManager }

    private func bearer(_ token: String?) throws -> String {
        guard let token, !token.isEmpty, !token.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw CloudError(.needsSignIn, service: .googleDrive).driveError
        }
        return "Bearer " + token
    }

    private func checkAvailable() throws {
        guard availability == .ready else { throw CloudError(.needsSignIn, service: .googleDrive).driveError }
        try Task.checkCancellation()
    }

    private func mediaURL(fileID: String) -> URL {
        Self.endpoint(apiBase: apiBase, path: ["files", fileID], query: [("alt", "media")])
    }

    private func metadata(for fileID: String) async throws -> File {
        guard Self.isFileID(fileID) else { throw CloudError(.invalidResponse, service: .googleDrive) }
        let url = Self.endpoint(apiBase: apiBase, path: ["files", fileID], query: [("fields", Self.fileFields)])
        let file = try await client.json(File.self, CloudRequest(url: url))
        guard file.id == fileID else { throw CloudError(.invalidResponse, service: .googleDrive) }
        return file
    }

    private func cachedMetadata(for fileID: String, cache: inout [String: File]) async throws -> File {
        if let file = cache[fileID] { return file }
        let file = try await metadata(for: fileID)
        cache[fileID] = file
        return file
    }

    private func resolvedMetadata(for fileID: String, cache: inout [String: File]) async throws -> File {
        var file = try await cachedMetadata(for: fileID, cache: &cache)
        var visited: Set<String> = [fileID]
        while file.mimeType == Self.shortcutMIME {
            guard let target = file.shortcutDetails?.targetId, visited.count < 8, visited.insert(target).inserted else {
                throw CloudError(.invalidResponse, service: .googleDrive)
            }
            // UNVERIFIED: needs a live account
            // Check whether an accessible picked shortcut can target a file whose separate share link needs a resource key.
            file = try await cachedMetadata(for: target, cache: &cache)
        }
        return file
    }

    // UNVERIFIED: needs a live account
    // A folder pick may grant only the folder. No result or permission failure means the user must pick the files directly.
    private func childrenOfPickedFolder(_ folderID: String) async throws -> [File] {
        struct Page: Decodable {
            let files: [File]
            let nextPageToken: String?
        }
        guard allowsPickedFolderChildren, Self.isFileID(folderID) else { return [] }
        // UNVERIFIED: needs a live account
        // The q grammar for a literal backslash is unverified. Such identifiers are rejected by `isFileID`.
        let escaped = folderID.replacingOccurrences(of: "'", with: "\\'")
        let query = [("q", "'\(escaped)' in parents and trashed = false"), ("fields", "nextPageToken,files(\(Self.fileFields))")]
        var videos: [String: File] = [:]
        var seen: Set<String> = []
        var pageToken: String?
        repeat {
            try checkAvailable()
            let items = query + (pageToken.map { [("pageToken", $0)] } ?? [])
            let url = Self.endpoint(apiBase: apiBase, path: ["files"], query: items)
            let page: Page
            do { page = try await client.json(Page.self, CloudRequest(url: url)) }
            catch let error as CloudError where error.filePermissionDenied && pageToken == nil { return [] }
            for file in page.files where file.isVideo && Self.isFileID(file.id) { videos[file.id] = file }
            pageToken = page.nextPageToken.flatMap { $0.isEmpty ? nil : $0 }
            if let pageToken, !seen.insert(pageToken).inserted { throw CloudError(.invalidResponse, service: .googleDrive) }
            // Fail the whole selection rather than indefinitely accumulating malformed pagination or saving a partial list.
            guard seen.count <= 1_000, videos.count <= Self.maximumPickedVideos else { throw CloudError(.tooLarge, service: .googleDrive) }
        } while pageToken != nil
        return Array(videos.values)
    }

    private static func isFileID(_ id: String) -> Bool {
        !id.isEmpty && id != "." && id != ".." && !id.contains("\\")
            && !id.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    private static func endpoint(apiBase: URL, path: [String], query: [(String, String)]) -> URL {
        var components = URLComponents(url: apiBase, resolvingAgainstBaseURL: false)!
        components.percentEncodedPath += "/" + path.map(CloudForm.escape).joined(separator: "/")
        components.percentEncodedQuery = String(decoding: CloudForm.encode(query), as: UTF8.self)
        return components.url!
    }

    private struct File: Decodable {
        struct Shortcut: Decodable { let targetId: String? }

        let id: String
        let name: String
        let mimeType: String
        let size: Int64?
        let md5Checksum: String?
        let modifiedTime: String?
        let shortcutDetails: Shortcut?

        var isVideo: Bool { mimeType.hasPrefix("video/") && !name.isEmpty }
        var version: String? { md5Checksum.flatMap { $0.isEmpty ? nil : $0 } ?? modifiedTime.flatMap { $0.isEmpty ? nil : $0 } }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            id = try fields.decode(String.self, forKey: .id)
            name = try fields.decode(String.self, forKey: .name)
            mimeType = try fields.decode(String.self, forKey: .mimeType)
            md5Checksum = try fields.decodeIfPresent(String.self, forKey: .md5Checksum)
            modifiedTime = try fields.decodeIfPresent(String.self, forKey: .modifiedTime)
            shortcutDetails = try fields.decodeIfPresent(Shortcut.self, forKey: .shortcutDetails)
            if let text = try? fields.decode(String.self, forKey: .size) {
                size = Int64(text)
            } else {
                size = try? fields.decode(Int64.self, forKey: .size)
            }
        }

        private enum CodingKeys: String, CodingKey {
            case id, name, mimeType, size, md5Checksum, modifiedTime, shortcutDetails
        }

        func picked(accountKey: String, at date: Date) -> CloudPickedItem {
            CloudPickedItem(accountKey: accountKey, fileID: id, name: name, mimeType: mimeType, size: size,
                            version: version, addedAt: date)
        }
    }
}
