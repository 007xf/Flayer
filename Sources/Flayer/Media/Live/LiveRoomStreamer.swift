import CoreFoundation
import Foundation

/// Public profile metadata for a single open. The live resolver, its login store and its
/// retries are deliberately not owners of this request.
@MainActor
final class LiveRoomStreamer {
    typealias Fetch = @Sendable (URLRequest, Int) async throws -> Data
    nonisolated private static let maximumBytes = 64 * 1024
    /// Runs once, before the first lookup: a test puts its own network here.
    var configureSession: ((URLSessionConfiguration) -> Void)?
    /// The name is asked for the way the room itself is, through the system's proxy when there is one. Unlike
    /// `VodPublicMetadataTransport`, nothing here looks at which machine that connects to, so only the one public address may be asked.
    lazy var fetch: Fetch = {
        let configuration = URLSessionConfiguration.ephemeral
        configureSession?(configuration)
        return Self.lookup(through: LiveHTTPBodyPool(configuration: configuration))
    }()

    /// The pool keeps no cookies and no logins, follows no redirect and gives up at the request's time limit.
    nonisolated private static func lookup(through pool: LiveHTTPBodyPool) -> Fetch {
        { request, limit in
            try Task.checkCancellation()
            guard limit > 0, let clean = canonical(request) else { throw VodClientError.unsupportedEndpoint }
            let reply = try await pool.load(clean, limit: min(limit, maximumBytes))
            guard (200...299).contains(reply.http.statusCode) else { throw VodClientError.httpStatus(reply.http.statusCode) }
            return reply.data
        }
    }

    nonisolated private static let profileAddress = "https://api.live.bilibili.com/live_user/v1/Master/info?uid="
    nonisolated private static func profileRequest(uid: UInt64) -> URLRequest? {
        guard uid > 0, let url = URL(string: profileAddress + String(uid)) else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("Flayer", forHTTPHeaderField: "User-Agent")
        return request
    }
    /// The same request made anew, without whatever else came with it; nil for any other address.
    nonisolated private static func canonical(_ request: URLRequest) -> URLRequest? {
        guard request.httpMethod == "GET", request.httpBody == nil, request.httpBodyStream == nil,
              let address = request.url?.absoluteString, address.hasPrefix(profileAddress),
              let uid = positiveUID(String(address.dropFirst(profileAddress.count))),
              let clean = profileRequest(uid: uid), clean.url?.absoluteString == address else { return nil }
        return clean
    }

    private struct Identity: Equatable {
        let roomID: String
        let uid: UInt64
        func matches(_ room: LiveRoomInfo) -> Bool {
            room.isLive == true && room.platform.id == "bilibili" && room.roomID == roomID
                && (room.biliStreamerUID == nil || room.biliStreamerUID == uid)
        }
    }
    private var identity: Identity?
    private var name: String?
    private(set) var task: Task<Void, Never>?

    /// JSON numbers and decimal strings are accepted; booleans, fractions and zero aren't UIDs.
    nonisolated static func positiveUID(_ value: Any?) -> UInt64? {
        let digits: String
        if let number = value as? NSNumber {
            guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            digits = number.stringValue
        } else if let string = value as? String { digits = string }
        else { return nil }
        guard !digits.isEmpty, digits.utf8.count <= 20, digits.utf8.allSatisfy({ (48...57).contains($0) }),
              let uid = UInt64(digits), uid > 0 else { return nil }
        return uid
    }

    private struct Profile: Decodable {
        struct Payload: Decodable {
            struct Info: Decodable { let uname: String }
            let info: Info
        }
        let code: Int
        let data: Payload
    }

    /// The network wait and bounded decoding run outside the player actor.
    nonisolated private static func loadName(_ request: URLRequest, limit: Int, get: Fetch) async -> String? {
        guard !Task.isCancelled, let data = try? await get(request, limit), !Task.isCancelled,
              data.count <= limit, let profile = try? JSONDecoder().decode(Profile.self, from: data),
              profile.code == 0 else { return nil }
        let text = LiveNativeUtilities.clean(profile.data.info.uname).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    func start(_ room: LiveRoomInfo, publish: @escaping @MainActor (String) -> Void) {
        guard task == nil, room.isLive == true, room.platform.id == "bilibili",
              let uid = room.biliStreamerUID, let request = Self.profileRequest(uid: uid) else { return }
        let target = Identity(roomID: room.roomID, uid: uid)
        identity = target
        let get = fetch, limit = Self.maximumBytes
        task = Task { [weak self] in
            guard let text = await Self.loadName(request, limit: limit, get: get), !Task.isCancelled,
                  let self, identity == target else { return }
            name = text
            publish(text)
        }
    }

    func applying(to incoming: LiveRoomResolution) -> LiveRoomResolution {
        guard let name, identity?.matches(incoming.room) == true else { return incoming }
        var result = incoming
        result.room.streamer = name
        return result
    }

    func matches(_ room: LiveRoomInfo) -> Bool { identity?.matches(room) == true }

    func cancel() {
        task?.cancel(); task = nil
        identity = nil; name = nil
    }
}
