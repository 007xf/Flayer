import Foundation

/// Only this validated URL is configuration. Never serialize login credentials, share passcodes or save confirmations.
struct VodPanSouEndpoint: Hashable, Codable, Sendable {
    let baseURL: URL
    init(_ value: String) throws {
        guard value.utf8.count <= 2048, !value.isEmpty,
              !value.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0) }),
              !value.contains("\\"), var c = URLComponents(string: value),
              let scheme = c.scheme?.lowercased(), let host = c.host?.lowercased(), !host.isEmpty,
              c.user == nil, c.password == nil, c.query == nil, c.fragment == nil,
              !(c.percentEncodedHost ?? "").contains("%"),
              c.port.map({ (1...65535).contains($0) }) ?? true else { throw VodPanSouError.invalidEndpoint }
        // HTTP is for a literal loopback address only. Credentials on LAN/Internet require HTTPS.
        let fixedHost = scheme == "http" && host == "localhost" ? "127.0.0.1" : host
        let isLoopback = ["127.0.0.1", "[::1]", "::1"].contains(fixedHost)
        guard scheme == "https" || (scheme == "http" && isLoopback) else { throw VodPanSouError.invalidEndpoint }
        let segments = c.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
        let useful = segments.filter { !$0.isEmpty }
        guard !c.percentEncodedPath.contains("//"), useful.allSatisfy({ $0 != "." && $0 != ".." && $0.utf8.allSatisfy(panSouPathByte) }) else {
            throw VodPanSouError.invalidEndpoint
        }
        c.scheme = scheme; c.host = fixedHost
        if c.port == (scheme == "https" ? 443 : 80) { c.port = nil }
        c.percentEncodedPath = useful.isEmpty ? "" : "/" + useful.joined(separator: "/")
        guard let url = c.url, url.host != nil else { throw VodPanSouError.invalidEndpoint }
        baseURL = url
    }
    private enum CodingKeys: String, CodingKey { case baseURL }
    init(from decoder: Decoder) throws {
        try self.init(decoder.container(keyedBy: CodingKeys.self).decode(String.self, forKey: .baseURL))
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(baseURL.absoluteString, forKey: .baseURL)
    }
}

private func panSouPathByte(_ byte: UInt8) -> Bool {
    (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || [45, 46, 95, 126].contains(byte)
}

struct VodPanSouGate: Sendable {
    var masterEnabled = false
    var featureEnabled = false
    var enabled: Bool { masterEnabled && featureEnabled }
}

enum VodPanSouError: Error, Sendable, Equatable {
    case disabled, invalidEndpoint, invalidInput, invalidResponse, responseTooLarge, redirectRefused
    case credentialUnavailable, unauthenticated, forbidden, rateLimited, network, timeout, server(Int)
    case staleSession, invalidLink, linkLocked, noSpace, unsupportedWrite, confirmationRequired, invalidDestination
    case writeOutcomeUnknown
}

struct VodPanSouFilter: Sendable {
    var include: [String] = []
    var exclude: [String] = []
    func normalized() throws -> Self {
        func words(_ input: [String]) throws -> [String] {
            guard input.count <= 12 else { throw VodPanSouError.invalidInput }
            var seen: Set<String> = []
            return try input.compactMap {
                let word = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                guard word.utf8.count <= 96, !word.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                    throw VodPanSouError.invalidInput
                }
                return !word.isEmpty && seen.insert(word.lowercased()).inserted ? word : nil
            }
        }
        return try .init(include: words(include), exclude: words(exclude))
    }
    func matches(_ note: String) -> Bool {
        let value = note.lowercased()
        return !exclude.contains { value.contains($0.lowercased()) } &&
            (include.isEmpty || include.contains { value.contains($0.lowercased()) })
    }
}

struct VodPanSouHealth: Sendable, Equatable { let authenticationEnabled: Bool? }

/// Holds a link or names from the user's drive, which must not reach a log or a report: printing it gives only the type.
protocol VodPanSouRedacted: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {}
extension VodPanSouRedacted {
    var description: String { "\(Self.self)(redacted)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// Not Codable: the optional extraction code is process-local and deliberately absent from logs and mirrors.
struct VodPanSouShare: Sendable, Equatable, VodPanSouRedacted {
    let url: URL
    let extractionCode: String?

    init?(_ raw: String, extractionCode: String?) {
        guard raw.utf8.count <= 2048, !raw.contains("\\"),
              let c = URLComponents(string: raw), c.scheme?.lowercased() == "https",
              c.host?.lowercased() == "pan.quark.cn", c.user == nil, c.password == nil,
              c.port == nil || c.port == 443, c.percentEncodedHost?.lowercased() == "pan.quark.cn" else { return nil }
        let path = c.percentEncodedPath.hasSuffix("/") ? String(c.percentEncodedPath.dropLast()) : c.percentEncodedPath
        let p = path.split(separator: "/", omittingEmptySubsequences: false)
        guard p.count == 3, p[0].isEmpty, p[1] == "s", (1...128).contains(p[2].utf8.count),
              p[2].utf8.allSatisfy({ panSouPathByte($0) && $0 != 46 && $0 != 126 }),
              let normalized = URL(string: "https://pan.quark.cn/s/\(p[2])") else { return nil }
        // Do not carry tracking fields, fragments or callback URLs into the next request.
        let codes = (c.queryItems ?? []).filter { ["pwd","password"].contains($0.name.lowercased()) }.compactMap(\.value)
        let nonempty = Set((codes + [extractionCode].compactMap { $0 }).filter { !$0.isEmpty })
        guard nonempty.count <= 1, nonempty.allSatisfy(Self.allowsPasscode) else { return nil }
        self.url = normalized; self.extractionCode = nonempty.first
    }
    /// Whether a typed passcode can be one.
    static func allowsPasscode(_ code: String) -> Bool {
        !code.isEmpty && code.utf8.count <= 64
            && !code.unicodeScalars.contains(where: CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains)
    }
}

struct VodPanSouResult: Sendable, Identifiable {
    var id: URL { share.url }
    let share: VodPanSouShare
    let title: String
    let source: String?
    let sourceDate: Date?
    /// Not part of upstream's MergedLink. Only set if a compatible server explicitly supplies a byte count.
    let sizeBytes: Int64?
    /// An explicitly supplied/labeled size, not inferred from duration or resolution.
    let sizeText: String?
    /// Random instance/session provenance. A result from another instance is never submitted for checking or saving.
    let session: UUID
}

struct VodPanSouPage: Sendable {
    let results: [VodPanSouResult]
    let truncated: Bool
}

enum VodPanSouTransferCapability: Sendable, Equatable { case disabled, readOnly, explicitConfirmation }

enum VodPanSouValidity: String, Sendable, Equatable {
    case ok, bad, locked, unsupported, uncertain
}

struct VodPanSouCheck: Sendable, Equatable {
    let url: URL
    let state: VodPanSouValidity
    let checkedAt: Date?
    let expiresAt: Date?
    /// A cache timeout makes the last observation stale; it does not invalidate the share.
    func displayState(at date: Date) -> VodPanSouValidity {
        if let expiresAt, expiresAt <= date { return .uncertain }; return state
    }
}

struct VodPanSouDestination: Sendable, Equatable, VodPanSouRedacted {
    let accountID: String
    let folderID: String
    /// Absolute path within the chosen Quark account, never a local filesystem or playback URL.
    let folderPath: String

    init(accountID: String, folderID: String, folderPath: String) throws {
        guard Self.validID(accountID), Self.validID(folderID), Self.validPath(folderPath) else { throw VodPanSouError.invalidDestination }
        self.accountID = accountID; self.folderID = folderID; self.folderPath = folderPath
    }
    /// What the path of anything in this folder begins with.
    var pathPrefix: String { folderPath == "/" ? "/" : folderPath + "/" }
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.accountID.utf8.elementsEqual(rhs.accountID.utf8) && lhs.folderID.utf8.elementsEqual(rhs.folderID.utf8) && lhs.folderPath.utf8.elementsEqual(rhs.folderPath.utf8)
    }
    static func validID(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 256 && value == value.trimmingCharacters(in: .whitespacesAndNewlines)
            && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }
    static func validPath(_ value: String) -> Bool {
        // By the bytes: a combining mark after a slash forms one `Character` with it.
        let bytes = value.utf8
        let escapes = bytes.split(separator: 37).dropFirst().map { String(decoding: $0.prefix(2), as: UTF8.self).lowercased() }
        guard bytes.first == 47, bytes.count <= 2048, !bytes.contains(92), !escapes.contains(where: ["2e", "2f", "5c", "25", "00"].contains),
              !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return false }
        if value == "/" { return true }
        let parts = bytes.dropFirst().split(separator: 47, omittingEmptySubsequences: false)
        return parts.allSatisfy { !$0.isEmpty && !$0.elementsEqual(".".utf8) && !$0.elementsEqual("..".utf8) }
    }
}

/// One confirmed save. `id` is the ticket: a writer must never save twice for the same one.
struct VodPanSouSaveRequest: Sendable {
    let id: UUID
    let share: VodPanSouShare
    let destination: VodPanSouDestination
    /// What the user saw before confirming; a share that has another number of top-level items by now is not saved.
    let expectedTopLevelItems: Int?
}
/// A writer must verify the active Quark account and the destination folder, and return the path of every file it saved.
/// A thrown `QuarkFSSaveError` other than `.outcomeUnknown` and `.noAnswer` states that nothing was saved, and so does a `VodPanSouError`
/// other than `.writeOutcomeUnknown`. After dispatch only an unknown outcome may be thrown.
protocol VodPanSouAuthorizedWriter: Sendable {
    func save(_ request: VodPanSouSaveRequest) async throws -> VodPanSouSavedShare
}
struct VodPanSouSavedShare: Sendable, Equatable, VodPanSouRedacted {
    struct Item: Sendable, Equatable, VodPanSouRedacted {
        /// Absolute path within the chosen Quark account.
        let path: String
        let sizeBytes: Int64
        let isVideo: Bool
    }
    /// Whether `items` names every file. Anything but `complete` is still a finished save.
    enum Listing: String, Sendable, Decodable { case complete, truncated, unavailable }
    let accountID: String
    let destinationFolderID: String
    let items: [Item]
    /// Saved files left out because their path is not certain.
    let skippedItems: Int
    let listing: Listing
    /// Whether the WebDAV server was told to read its folders again.
    let directoryRefreshed: Bool
}
/// The UI may display these fields, then send the exact ticket and reviewed selection on a separate user action.
struct VodPanSouTransferIntent: Sendable, VodPanSouRedacted {
    let id: UUID
    let shareURL: URL
    let title: String
    let destination: VodPanSouDestination
    let expectedTopLevelItems: Int?
    let expiresAt: Date
}

extension VodPanSouError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .disabled: return FL("请先开启影视与自建 PanSou 功能")
        case .invalidEndpoint: return FL("PanSou 地址无效；请使用 HTTPS，或本机回环地址")
        case .invalidInput: return FL("搜索词、筛选条件或批次数量超出范围")
        case .invalidResponse: return FL("PanSou 返回了无法识别的数据")
        case .responseTooLarge: return FL("PanSou 响应过大；请缩小搜索范围")
        case .redirectRefused: return FL("PanSou 要求跳转；请直接配置实例最终地址")
        case .credentialUnavailable: return FL("无法读取或更新 PanSou 专用钥匙串项目")
        case .unauthenticated: return FL("尚未登录或登录已失效")
        case .forbidden: return FL("实例拒绝了此操作，请检查权限或认证设置")
        case .rateLimited: return FL("请求过多，请稍后再试")
        case .network: return FL("无法连接服务")
        case .timeout: return FL("连接超时")
        case .server(let code): return FL("服务返回错误（HTTP \(code)）")
        case .staleSession: return FL("实例或登录状态已改变，请重新搜索")
        case .invalidLink: return FL("分享链接已失效")
        case .linkLocked: return FL("分享需要正确的提取码")
        case .noSpace: return FL("目标网盘空间不足")
        case .unsupportedWrite: return FL("当前夸克连接只读，不支持转存")
        case .confirmationRequired: return FL("请重新核对分享、账号和目标文件夹后确认")
        case .invalidDestination: return FL("目标账号或文件夹无效")
        case .writeOutcomeUnknown: return FL("无法确认是否已保存，请到网盘查看")
        }
    }
}
