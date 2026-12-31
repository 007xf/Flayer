import Darwin
import Foundation
import Testing
@testable import Flayer

/// The six operations against a made-up QuarkFS on a real Unix socket. All accounts, folders, links and titles are invented.
@Suite("QuarkFS save entry: channel", .serialized, .timeLimit(.minutes(1))) struct QuarkFSSaveChannelTests {
    static let account = "acct_9f4c2a1b8e7d6c5a4b3c2d1e0f9a8b7c"
    static let link = "https://pan.quark.cn/s/example000001"
    static let ticket = UUID(uuidString: "AAAAAAAA-BBBB-4CCC-8DDD-000000000002")!

    /// What the server saw, for the test to read after the call.
    final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [[String: Any]] = []
        func add(_ request: [String: Any]?) { lock.withLock { list.append(request ?? ["nothing": true]) } }
        var requests: [[String: Any]] { lock.withLock { list } }
        var params: [String: Any] { requests.first?["params"] as? [String: Any] ?? [:] }
    }

    private func channel(_ world: SaveEntryWorld, limit: TimeInterval = 20) -> QuarkFSSaveChannel {
        .init(discovery: world.discovery, timeLimit: { _ in limit })
    }
    private func request(passcode: String? = "a1b2", items: Int? = 1) throws -> VodPanSouSaveRequest {
        .init(id: Self.ticket, share: try #require(VodPanSouShare(Self.link, extractionCode: passcode)),
              destination: try .init(accountID: Self.account, folderID: "fld_example_002", folderPath: "/剧集"), expectedTopLevelItems: items)
    }
    static let saved: [String: Any] = [
        "accountId": account, "destinationFolderId": "fld_example_002", "destinationFolderPath": "/剧集",
        "savedItems": [["path": "/剧集/星环战记/星环战记.S01E01.mkv", "sizeBytes": 3_221_225_472, "isVideo": true, "formatType": "video/x-matroska"],
                       ["path": "/剧集/星环战记/星环战记.S01E01.srt", "sizeBytes": 81_920, "isVideo": false]],
        "savedFileCount": 2, "skippedItemCount": 1, "listing": "truncated", "dirCacheRefreshed": true, "deduplicated": false,
    ]
    /// Runs one save against a scripted answer and gives the error it ends with.
    private func failure(ofSave script: @escaping @Sendable (SaveEntryServer.Peer, [String: Any]?) -> Void) async throws -> QuarkFSSaveError? {
        try await failure(script) { _ = try await $0.save(try request()) }
    }
    private func failure(ofRead script: @escaping @Sendable (SaveEntryServer.Peer, [String: Any]?) -> Void) async throws -> QuarkFSSaveError? {
        try await failure(script) { _ = try await $0.status() }
    }
    private func failure(_ script: @escaping @Sendable (SaveEntryServer.Peer, [String: Any]?) -> Void,
                         _ call: (QuarkFSSaveChannel) async throws -> Void) async throws -> QuarkFSSaveError? {
        let world = try SaveEntryWorld(); defer { world.remove() }
        try world.turnOn()
        let server = try SaveEntryServer(world) { peer, _ in script(peer, peer.request()) }; defer { server.stop() }
        do { try await call(channel(world)); return nil }
        catch let error as QuarkFSSaveError {
            #expect(server.connections == 1, "a request must not be sent again")
            return error
        }
    }

    // MARK: What is sent and what comes back

    @Test func statusSendsOneFramedEnvelope() async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        try world.turnOn()
        let seen = Seen()
        let server = try SaveEntryServer(world) { peer, _ in
            let request = peer.request()
            seen.add(request)
            peer.succeed(request, ["signedIn": true, "accountId": Self.account, "totalBytes": 100, "usedBytes": 40, "freeBytes": 60,
                                   "webdavRunning": true, "appVersion": "2.1.0", "later": 1])
        }; defer { server.stop() }
        let status = try await channel(world).status()
        #expect(status == .init(signedIn: true, credentialUnavailable: nil, accountId: Self.account, totalBytes: 100, usedBytes: 40,
                                freeBytes: 60, webdavRunning: true, appVersion: "2.1.0"))
        let request = try #require(seen.requests.first)
        #expect(Set(request.keys) == ["protocolVersion", "requestId", "token", "op", "params"])
        #expect(request["protocolVersion"] as? Int == 1 && request["op"] as? String == "status")
        #expect(request["token"] as? String == SaveEntryWorld.token && seen.params.isEmpty)
        #expect(UUID(uuidString: request["requestId"] as? String ?? "") != nil)
        #expect(server.connections == 1)
    }

    @Test func aSignInThatCannotBeReadIsReported() async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        try world.turnOn()
        let server = try SaveEntryServer(world) { peer, _ in
            peer.succeed(peer.request(), ["signedIn": true, "credentialUnavailable": true, "webdavRunning": false, "appVersion": "2.1.0"])
        }; defer { server.stop() }
        #expect(try await channel(world).status() == .init(signedIn: true, credentialUnavailable: true, accountId: nil, totalBytes: nil,
                                                           usedBytes: nil, freeBytes: nil, webdavRunning: false, appVersion: "2.1.0"))
    }

    @Test func aFolderPage() async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        try world.turnOn()
        let seen = Seen()
        let server = try SaveEntryServer(world) { peer, _ in
            let request = peer.request()
            seen.add(request)
            peer.succeed(request, ["accountId": Self.account, "parentFolderId": "0", "folders": [["folderId": "fld_example_002", "name": "剧集"]],
                                   "skippedFolderCount": 1, "page": 2, "hasMore": true])
        }; defer { server.stop() }
        let page = try await channel(world).folders(in: "0", accountID: Self.account, page: 2)
        #expect(page == .init(accountId: Self.account, parentFolderId: "0", folders: [.init(folderId: "fld_example_002", name: "剧集")],
                              skippedFolderCount: 1, page: 2, hasMore: true))
        #expect(seen.requests.first?["op"] as? String == "list_folders")
        #expect(seen.params as NSDictionary == ["parentFolderId": "0", "expectedAccountId": Self.account, "page": 2] as NSDictionary)
    }

    @Test func aShareIsInspected() async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        try world.turnOn()
        let seen = Seen()
        let server = try SaveEntryServer(world) { peer, _ in
            let request = peer.request()
            seen.add(request)
            peer.succeed(request, ["accountId": Self.account, "shareId": "example000001", "title": "星环战记", "topLevelItemCount": 1, "saveable": false,
                                   "notSaveableReason": "own_share", "fileCount": 3, "folderCount": 1, "totalSizeBytes": 6_442_450_944,
                                   "skippedItemCount": 0, "truncated": true, "freeBytes": 9_000_000_000, "hasEnoughSpace": NSNull(), "items": []])
        }; defer { server.stop() }
        let share = try #require(VodPanSouShare(Self.link, extractionCode: "a1b2"))
        let answer = try await channel(world).inspect(share, accountID: Self.account)
        #expect(answer == .init(accountId: Self.account, title: "星环战记", topLevelItemCount: 1, saveable: false, notSaveableReason: "own_share",
                                fileCount: 3, folderCount: 1, totalSizeBytes: 6_442_450_944, skippedItemCount: 0, truncated: true,
                                freeBytes: 9_000_000_000, hasEnoughSpace: nil))
        #expect(seen.requests.first?["op"] as? String == "inspect_share")
        #expect(seen.params as NSDictionary == ["shareUrl": Self.link, "passcode": "a1b2", "expectedAccountId": Self.account] as NSDictionary)
    }

    @Test func aFolderIsCreated() async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        try world.turnOn()
        let seen = Seen()
        let server = try SaveEntryServer(world) { peer, _ in
            let request = peer.request()
            seen.add(request)
            peer.succeed(request, ["accountId": Self.account, "parentFolderId": "0", "folderId": "fld_example_003", "name": "电影",
                                   "folderPath": "/电影", "created": true, "dirCacheRefreshed": true, "deduplicated": false])
        }; defer { server.stop() }
        let root = try VodPanSouDestination(accountID: Self.account, folderID: "0", folderPath: "/")
        let folder = try await channel(world).createFolder(" 电影\n", in: root, id: Self.ticket)
        #expect(folder == (try VodPanSouDestination(accountID: Self.account, folderID: "fld_example_003", folderPath: "/电影")))
        #expect(seen.requests.first?["op"] as? String == "create_folder")
        #expect(seen.params as NSDictionary == ["idempotencyKey": Self.ticket.uuidString, "expectedAccountId": Self.account, "parentFolderId": "0",
                                                "parentFolderPath": "/", "name": "电影"] as NSDictionary)
    }

    /// A combining mark right after the slash forms one character with it.
    @Test func aFolderNameMayBeginWithAMark() async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        try world.turnOn()
        let name = "\u{301}电影"
        let server = try SaveEntryServer(world) { peer, _ in
            peer.succeed(peer.request(), ["accountId": Self.account, "parentFolderId": "0", "folderId": "fld_example_003", "name": name,
                                          "folderPath": "/" + name, "created": true, "dirCacheRefreshed": true, "deduplicated": false])
        }; defer { server.stop() }
        let root = try VodPanSouDestination(accountID: Self.account, folderID: "0", folderPath: "/")
        #expect(try await channel(world).createFolder(name, in: root, id: Self.ticket).folderPath.utf8.elementsEqual(("/" + name).utf8))
    }

    @Test(arguments: ["剧集/电影", "剧集/\u{301}电影"]) func aFolderFurtherDownIsNotTheOneAskedFor(name: String) async throws {
        let root = try VodPanSouDestination(accountID: Self.account, folderID: "0", folderPath: "/")
        #expect(try await failure({ $0.succeed($1, ["accountId": Self.account, "parentFolderId": "0", "folderId": "fld_example_003", "name": name,
                                                    "folderPath": "/" + name, "created": true, "dirCacheRefreshed": true, "deduplicated": false]) }) {
            _ = try await $0.createFolder("电影", in: root, id: Self.ticket)
        } == .outcomeUnknown)
    }

    /// The folder may exist, but not where it was asked for: never "not created".
    @Test(arguments: ["accountId": "acct_00000000000000000000000000000000", "parentFolderId": "fld_other", "folderPath": "/别处/电影",
                      "folderId": ""] as [String: String])
    func aCreatedFolderThatIsNotTheOneAskedForIsUnconfirmed(field: String, value: String) async throws {
        var answer: [String: any Sendable] = ["accountId": Self.account, "parentFolderId": "0", "folderId": "fld_example_003", "name": "电影",
                                              "folderPath": "/电影", "created": true, "dirCacheRefreshed": true, "deduplicated": false]
        answer[field] = value
        let changed = answer
        let root = try VodPanSouDestination(accountID: Self.account, folderID: "0", folderPath: "/")
        #expect(try await failure({ $0.succeed($1, changed) }) {
            _ = try await $0.createFolder("电影", in: root, id: Self.ticket)
        } == .outcomeUnknown)
    }

    @Test(arguments: ["complete": .complete, "truncated": .truncated, "unavailable": .unavailable] as [String: VodPanSouSavedShare.Listing])
    func aShareIsSaved(word: String, listing: VodPanSouSavedShare.Listing) async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        try world.turnOn()
        let seen = Seen()
        let server = try SaveEntryServer(world) { peer, _ in
            let request = peer.request()
            seen.add(request)
            peer.succeed(request, Self.saved.merging(["listing": word]) { $1 })
        }; defer { server.stop() }
        let saved = try await channel(world).save(try request())
        #expect(saved == .init(accountID: Self.account, destinationFolderID: "fld_example_002",
                               items: [.init(path: "/剧集/星环战记/星环战记.S01E01.mkv", sizeBytes: 3_221_225_472, isVideo: true),
                                       .init(path: "/剧集/星环战记/星环战记.S01E01.srt", sizeBytes: 81_920, isVideo: false)],
                               skippedItems: 1, listing: listing, directoryRefreshed: true))
        #expect(seen.requests.first?["op"] as? String == "save_share")
        #expect(seen.params as NSDictionary == ["idempotencyKey": Self.ticket.uuidString, "expectedAccountId": Self.account, "shareUrl": Self.link,
                                                "passcode": "a1b2", "destinationFolderId": "fld_example_002", "destinationFolderPath": "/剧集",
                                                "expectedTopLevelItemCount": 1] as NSDictionary)
    }

    @Test func whatIsNotKnownIsLeftOut() async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        try world.turnOn()
        let seen = Seen()
        let server = try SaveEntryServer(world) { peer, _ in
            let request = peer.request()
            seen.add(request)
            peer.succeed(request, Self.saved)
        }; defer { server.stop() }
        _ = try await channel(world).save(try request(passcode: nil, items: nil))
        #expect(seen.params["passcode"] == nil && seen.params["expectedTopLevelItemCount"] == nil && seen.params.count == 5)
    }

    @Test func theFolderListIsReadAgain() async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        try world.turnOn()
        let seen = Seen()
        let server = try SaveEntryServer(world) { peer, _ in
            let request = peer.request()
            seen.add(request)
            peer.succeed(request, ["dirCacheRefreshed": false, "webdavRunning": false])
        }; defer { server.stop() }
        #expect(try await channel(world).refreshCache() == .init(dirCacheRefreshed: false, webdavRunning: false))
        #expect(seen.requests.first?["op"] as? String == "refresh_cache" && seen.params.isEmpty)
    }

    @Test func theTimeLimitsAreThoseOfTheContract() {
        let limits: [QuarkFSSaveChannel.Operation: TimeInterval] = [.status: 25, .listFolders: 30, .inspectShare: 40, .createFolder: 30,
                                                                    .saveShare: 160, .refreshCache: 15]
        for operation in QuarkFSSaveChannel.Operation.allCases { #expect(operation.timeLimit == limits[operation]) }
        #expect(QuarkFSSaveChannel.Operation.allCases.filter(\.writes) == [.createFolder, .saveShare])
    }

    // MARK: Refusals

    static let kinds: [(kind: String, fields: [String: any Sendable], error: QuarkFSSaveError)] = [
        ("entry_disabled", [:], .unavailable(.disabled)),
        ("version_not_supported", ["supportedProtocolVersions": [2]], .unavailable(.versionNotSupported)),
        ("invalid_request", ["field": "name"], .refused(.invalidRequest(field: "name"))),
        ("invalid_request", [:], .refused(.invalidRequest(field: nil))),
        ("not_signed_in", [:], .refused(.notSignedIn)),
        ("account_mismatch", [:], .refused(.accountChanged)),
        ("link_invalid", [:], .refused(.linkInvalid)),
        ("passcode_required", [:], .refused(.passcodeRequired)),
        ("passcode_wrong", [:], .refused(.passcodeWrong)),
        ("no_space", ["requiredBytes": 9, "freeBytes": 4], .refused(.noSpace(requiredBytes: 9, freeBytes: 4))),
        ("no_space", [:], .refused(.noSpace(requiredBytes: nil, freeBytes: nil))),
        ("destination_missing", ["reason": "id_mismatch"], .refused(.destinationMissing(.idMismatch))),
        ("destination_missing", ["reason": "not_found"], .refused(.destinationMissing(.notFound))),
        ("destination_missing", ["reason": "ambiguous_name"], .refused(.destinationMissing(.ambiguousName))),
        ("destination_missing", ["reason": "not_resolved_within_limits"], .refused(.destinationMissing(.notResolvedWithinLimits))),
        ("destination_missing", ["reason": "something_new"], .refused(.destinationMissing(nil))),
        ("share_not_saveable", ["reason": "name_conflict"], .refused(.shareNotSaveable(.nameConflict))),
        ("share_not_saveable", ["reason": "too_many_top_level_items"], .refused(.shareNotSaveable(.tooManyTopLevelItems))),
        ("share_not_saveable", ["reason": "empty_share"], .refused(.shareNotSaveable(.empty))),
        ("share_not_saveable", ["reason": "changed_since_inspection"], .refused(.shareNotSaveable(.changedSinceInspection))),
        ("share_not_saveable", ["reason": "collision_check_incomplete"], .refused(.shareNotSaveable(.collisionCheckIncomplete))),
        ("share_not_saveable", ["reason": "own_share"], .refused(.shareNotSaveable(.own))),
        ("rate_limited", ["retryAfterSeconds": 18], .refused(.rateLimited(retryAfterSeconds: 18))),
        ("busy", ["retryAfterSeconds": 2], .refused(.busy(retryAfterSeconds: 2))),
        ("unknown_cause", ["reason": "timeout", "httpStatus": 503, "providerCode": 7], .refused(.unknownCause(.timeout, httpStatus: 503, providerCode: 7))),
        ("unknown_cause", ["reason": "identity_unavailable"], .refused(.unknownCause(.identityUnavailable, httpStatus: nil, providerCode: nil))),
        ("unknown_cause", ["reason": "credential_unavailable"], .refused(.unknownCause(.credentialUnavailable, httpStatus: nil, providerCode: nil))),
        ("unknown_cause", ["reason": "journal_corrupt"], .refused(.unknownCause(.journalCorrupt, httpStatus: nil, providerCode: nil))),
        ("unknown_cause", ["reason": "collision_check_incomplete"],
         .refused(.unknownCause(.collisionCheckIncomplete, httpStatus: nil, providerCode: nil))),
    ]

    @Test(arguments: kinds.indices) func everyRefusalKeepsItsMeaning(index: Int) async throws {
        let (kind, fields, expected) = Self.kinds[index]
        #expect(try await failure(ofSave: { $0.refuse($1, kind, fields) }) == expected)
        #expect(try await failure(ofRead: { $0.refuse($1, kind, fields) }) == expected)
    }

    @Test func anUnknownOutcomeStaysUnknown() async throws {
        #expect(try await failure(ofSave: { $0.refuse($1, "outcome_unknown", ["reason": "task_timeout"]) }) == .outcomeUnknown)
        // A kind of a later QuarkFS says nothing about what happened.
        #expect(try await failure(ofSave: { $0.refuse($1, "something_new") }) == .outcomeUnknown)
        #expect(try await failure(ofRead: { $0.refuse($1, "something_new") }) == .noAnswer)
        #expect(try await failure(ofRead: { $0.refuse($1, "outcome_unknown") }) == .noAnswer)
    }

    /// Before QuarkFS has read a request it cannot repeat its ID.
    @Test func anAnswerWithoutAnIDCountsOnlyForTwoKinds() async throws {
        #expect(try await failure(ofSave: { peer, _ in peer.refuse(nil, "busy") }) == .refused(.busy(retryAfterSeconds: nil)))
        #expect(try await failure(ofSave: { peer, _ in peer.refuse(nil, "invalid_request") }) == .refused(.invalidRequest(field: nil)))
        #expect(try await failure(ofSave: { peer, _ in peer.refuse(nil, "link_invalid") }) == .outcomeUnknown)
        #expect(try await failure(ofSave: { peer, _ in peer.succeed(nil, Self.saved) }) == .outcomeUnknown)
    }

    // MARK: A stale token

    @Test func aStaleTokenIsReadAgainOnceAndTheTicketStaysTheSame() async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        try world.turnOn()
        let seen = Seen(), fresh = String(repeating: "Z", count: 43)
        let server = try SaveEntryServer(world) { peer, number in
            let request = peer.request()
            seen.add(request)
            guard number > 1 else {
                try? world.writeCredential(["token": fresh])
                return peer.refuse(request, "unauthorized")
            }
            peer.succeed(request, Self.saved)
        }; defer { server.stop() }
        #expect(try await channel(world).save(try request()).items.count == 2)
        #expect(seen.requests.map { $0["token"] as? String } == [SaveEntryWorld.token, fresh])
        #expect(seen.requests.map { ($0["params"] as? [String: Any])?["idempotencyKey"] as? String } == [Self.ticket.uuidString, Self.ticket.uuidString])
        #expect(Set(seen.requests.compactMap { $0["requestId"] as? String }).count == 2)
    }

    @Test func aTokenRefusedTwiceEndsTheCall() async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        try world.turnOn()
        let server = try SaveEntryServer(world) { peer, _ in peer.refuse(peer.request(), "unauthorized") }; defer { server.stop() }
        await #expect(throws: QuarkFSSaveError.unavailable(.enabledUnavailable)) { _ = try await channel(world).save(try request()) }
        #expect(server.connections == 2)
    }

    // MARK: Broken answers

    @Test(arguments: ["no answer", "half a header", "half an answer", "empty", "too long", "not JSON", "not UTF-8", "a list", "another ID", "no ID",
                      "another version", "no result", "a result of another shape", "neither", "a new listing word"])
    func aBrokenAnswerLeavesAWriteUnknown(what: String) async throws {
        let script: @Sendable (SaveEntryServer.Peer, [String: Any]?) -> Void = { peer, request in
            let id = request?["requestId"] ?? ""
            switch what {
            case "no answer": return
            case "half a header": peer.send(Data([0, 0]))
            case "half an answer": peer.send(Data([0, 0, 0, 40]) + Data(#"{"protocolVersion""#.utf8))
            case "empty": peer.send(Data([0, 0, 0, 0]))
            case "too long": peer.send(Data([0, 0x20, 0, 1]))
            case "not JSON": peer.answer(Data("ok".utf8))
            case "not UTF-8":
                // Broken in a field that Flayer does not know: everything it reads is fine.
                var bytes = try! JSONSerialization.data(withJSONObject: ["protocolVersion": 1, "requestId": id, "ok": true, "result": Self.saved,
                                                                         "later": "晴空物语"])
                bytes[bytes.range(of: Data("晴".utf8))!.lowerBound] = 0xFF
                peer.answer(bytes)
            case "a list": peer.answer(Data("[]".utf8))
            case "another ID": peer.answer(["protocolVersion": 1, "requestId": UUID().uuidString, "ok": true, "result": Self.saved])
            case "no ID": peer.answer(["protocolVersion": 1, "ok": true, "result": Self.saved])
            case "another version": peer.answer(["protocolVersion": 2, "requestId": id, "ok": true, "result": Self.saved])
            case "no result": peer.answer(["protocolVersion": 1, "requestId": id, "ok": true])
            case "a result of another shape": peer.succeed(request, ["accountId": Self.account])
            case "neither": peer.answer(["protocolVersion": 1, "requestId": id, "ok": false])
            default: peer.succeed(request, Self.saved.merging(["listing": "something_new"]) { $1 })
            }
        }
        #expect(try await failure(ofSave: script) == .outcomeUnknown)
        #expect(try await failure(ofRead: script) == .noAnswer)
    }

    // MARK: Before and after the last byte

    @Test func nobodyListeningMeansNotSent() async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        try world.turnOn()
        await #expect(throws: QuarkFSSaveError.notSent) { _ = try await channel(world).save(try request()) }
        await #expect(throws: QuarkFSSaveError.notSent) { _ = try await channel(world).status() }
    }

    /// The process that answers is not the one of the record: it gets no byte, so no token.
    @Test func anotherProcessBehindTheSocketGetsNothing() async throws {
        let world = try SaveEntryWorld(pid: getpid() + 100_000); defer { world.remove() }
        try world.turnOn()
        let (firstBytes, tell) = AsyncStream.makeStream(of: Data?.self)
        let server = try SaveEntryServer(world) { peer, _ in tell.yield(peer.read(1)) }; defer { server.stop() }
        await #expect(throws: QuarkFSSaveError.notSent) { _ = try await channel(world).save(try request()) }
        #expect(await firstBytes.first { _ in true } == .some(nil), "one connection, and it brought no byte")
    }

    /// More bytes than the socket holds, so the last one is never taken.
    private static let large = Data(repeating: 0x20, count: 60_000)

    @Test func aConnectionLostBeforeTheLastByteMeansNotSent() async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        let server = try SaveEntryServer(world) { peer, _ in _ = peer.read(4) }; defer { server.stop() }
        await #expect(throws: QuarkFSSaveSocket.Failure.notSent) {
            _ = try await QuarkFSSaveSocket.exchange(Self.large, at: world.socketPath, within: 20, keepsWaiting: true) { _ in true }
        }
    }

    @Test func aServerThatNeverReadsMeansNotSent() async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        let release = DispatchSemaphore(value: 0)
        let server = try SaveEntryServer(world) { _, _ in release.wait() }; defer { server.stop() }
        await #expect(throws: QuarkFSSaveSocket.Failure.notSent) {
            _ = try await QuarkFSSaveSocket.exchange(Self.large, at: world.socketPath, within: 0.05, keepsWaiting: true) { _ in true }
        }
        release.signal()
    }

    /// Two MiB is the longest answer there is; one byte more is not read, although all of it is there.
    @Test(arguments: [2_097_152, 2_097_153]) func aLongRequestAndALongAnswerArriveWhole(size: Int) async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        let answer = Data((0..<size).map { UInt8(truncatingIfNeeded: $0) })
        let server = try SaveEntryServer(world) { peer, _ in
            guard peer.requestBytes() == Self.large else { return }
            var rest = withUnsafeBytes(of: UInt32(answer.count).bigEndian) { Data($0) } + answer
            while !rest.isEmpty {
                let count = rest.withUnsafeBytes { Darwin.write(peer.fd, $0.baseAddress!, $0.count) }
                guard count > 0 else { return }
                rest = Data(rest.dropFirst(count))
            }
        }; defer { server.stop() }
        let got = try? await QuarkFSSaveSocket.exchange(Self.large, at: world.socketPath, within: 20, keepsWaiting: true) { _ in true }
        #expect(got == (size == 2_097_152 ? answer : nil))
    }

    @Test func aSocketPathThatDoesNotFitMeansNotSent() async throws {
        await #expect(throws: QuarkFSSaveSocket.Failure.notSent) {
            _ = try await QuarkFSSaveSocket.exchange(Data("{}".utf8), at: "/" + String(repeating: "a", count: 104), within: 1, keepsWaiting: true) { _ in true }
        }
    }

    @Test func noAnswerInTimeLeavesAWriteUnknown() async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        try world.turnOn()
        let release = DispatchSemaphore(value: 0)
        let server = try SaveEntryServer(world) { peer, number in
            let request = peer.request()
            if number < 3 { release.wait() } else { peer.succeed(request, ["signedIn": false, "webdavRunning": false, "appVersion": "2.1.0"]) }
        }; defer { server.stop() }
        await #expect(throws: QuarkFSSaveError.outcomeUnknown) { _ = try await channel(world, limit: 0.05).save(try request()) }
        release.signal()
        await #expect(throws: QuarkFSSaveError.noAnswer) { _ = try await channel(world, limit: 0.05).status() }
        release.signal()
        _ = try await channel(world).status()
        #expect(server.connections == 3, "neither call was sent again")
    }

    @Test func anAnswerThatStopsHalfwayEndsWithTheTimeLimit() async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        try world.turnOn()
        let server = try SaveEntryServer(world) { peer, _ in
            _ = peer.request()
            peer.send(Data([0, 0, 0, 9]) + Data("{".utf8))
            _ = peer.read(1)  // returns when the client leaves
        }; defer { server.stop() }
        await #expect(throws: QuarkFSSaveError.outcomeUnknown) { _ = try await channel(world, limit: 0.05).save(try request()) }
        await #expect(throws: QuarkFSSaveError.noAnswer) { _ = try await channel(world, limit: 0.05).status() }
    }

    // MARK: Leaving early

    /// A window that closes must not turn a save that succeeded into an unknown one.
    @Test func aSaveThatWasSentIsWaitedForAfterACancel() async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        try world.turnOn()
        let (sent, tell) = AsyncStream.makeStream(of: Void.self)
        let release = DispatchSemaphore(value: 0)
        let server = try SaveEntryServer(world) { peer, _ in
            let request = peer.request()
            tell.finish()
            release.wait()
            peer.succeed(request, Self.saved)
        }; defer { server.stop() }
        let channel = channel(world), request = try request()
        let task = Task { try await channel.save(request) }
        for await _ in sent {}
        task.cancel()
        release.signal()
        #expect(try await task.value.items.count == 2)
    }

    @Test func aReadEndsAtOnceWhenItIsCancelled() async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        try world.turnOn()
        let (sent, tell) = AsyncStream.makeStream(of: Void.self), (left, report) = AsyncStream.makeStream(of: Bool.self)
        let server = try SaveEntryServer(world) { peer, _ in
            _ = peer.request()
            tell.finish()
            // Ready when the client leaves. A client that stays is let go after ten seconds, so that the test ends.
            var end = pollfd(fd: peer.fd, events: Int16(POLLIN), revents: 0)
            report.yield(poll(&end, 1, 10_000) == 1)
        }; defer { server.stop() }
        let channel = channel(world, limit: 600)
        let task = Task { try await channel.status() }
        for await _ in sent {}
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(await left.first { _ in true } == true)
    }

    @Test func aSaveCancelledWhileQuarkFSStartsIsNotSent() async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        try world.turnOn()
        try world.writeOffRecord(reason: "starting")
        let server = try SaveEntryServer(world) { peer, _ in peer.succeed(peer.request(), Self.saved) }; defer { server.stop() }
        world.whenPausing { _ in
            try? world.writeRecord()
            withUnsafeCurrentTask { $0?.cancel() }
        }
        let channel = channel(world), request = try request()
        await #expect(throws: QuarkFSSaveError.notSent) { _ = try await Task { try await channel.save(request) }.value }
        #expect(server.connections == 0)
    }

    @Test func aTaskCancelledBeforehandSendsNothing() async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        let seen = Seen()
        let server = try SaveEntryServer(world) { peer, _ in if let request = peer.request() { seen.add(request) } }; defer { server.stop() }
        let path = world.socketPath
        await #expect { _ = try await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await QuarkFSSaveSocket.exchange(Data("{}".utf8), at: path, within: 5, keepsWaiting: true) { _ in true }
        }.value } throws: { if case QuarkFSSaveSocket.Failure.notSent = $0 { true } else { false } }
        #expect(seen.requests.isEmpty)
    }

    // MARK: Secrets

    @Test func nothingThatCanBePrintedHoldsASecretOrAName() async throws {
        let world = try SaveEntryWorld(); defer { world.remove() }
        try world.turnOn()
        let request = try request(passcode: "a1b2"), item = VodPanSouSavedShare.Item(path: "/剧集/星环战记.mkv", sizeBytes: 1, isVideo: true)
        let folder = QuarkFSFolderPage.Folder(folderId: "fld_example_002", name: "剧集")
        let values: [Any] = [
            channel(world), request, request.destination, try await world.discovery.find(), item, folder,
            VodPanSouSavedShare(accountID: Self.account, destinationFolderID: "fld_example_002", items: [item], skippedItems: 0, listing: .complete,
                                directoryRefreshed: true),
            VodPanSouTransferIntent(id: Self.ticket, shareURL: request.share.url, title: "星环战记", destination: request.destination,
                                    expectedTopLevelItems: 1, expiresAt: .distantFuture),
            QuarkFSFolderPage(accountId: Self.account, parentFolderId: "0", folders: [folder], skippedFolderCount: 0, page: 1, hasMore: false),
            QuarkFSShareInspection(accountId: Self.account, title: "星环战记", topLevelItemCount: 1, saveable: true, notSaveableReason: nil,
                                   fileCount: 1, folderCount: 0, totalSizeBytes: 1, skippedItemCount: 0, truncated: false, freeBytes: 2,
                                   hasEnoughSpace: true),
        ]
        for value in values {
            var dumped = ""
            dump(value, to: &dumped)
            for text in [dumped, String(describing: value), String(reflecting: value)] {
                for secret in [SaveEntryWorld.token, "a1b2", "example000001", "剧集", "星环战记", Self.account] {
                    #expect(!text.contains(secret), "\(type(of: value))")
                }
            }
        }
    }
}
