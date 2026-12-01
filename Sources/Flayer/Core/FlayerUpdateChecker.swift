import Foundation
import Observation

/// Version precedence for Flayer's dotted releases. Missing trailing components
/// count as zero, and pre-release identifiers use SemVer precedence rules.
struct FlayerReleaseVersion: Comparable, Sendable {
    let display: String
    private let numbers: [UInt64]
    private let prerelease: [Substring]?

    init?(_ tag: String) {
        guard tag.utf8.count <= 128 else { return nil }
        let display = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        let build = display.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false)
        guard let withoutBuild = build.first, build.count == 1 || Self.identifiers(build[1]) != nil else { return nil }
        let release = withoutBuild.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard let core = release.first else { return nil }
        let components = core.split(separator: ".", omittingEmptySubsequences: false)
        var numbers = components.compactMap { Self.isNumeric($0) ? UInt64($0) : nil }
        guard !numbers.isEmpty, numbers.count == components.count else { return nil }
        while numbers.count > 1 && numbers.last == 0 { numbers.removeLast() }
        let prerelease = release.count == 2 ? Self.identifiers(release[1]) : nil
        guard release.count == 1 || prerelease != nil else { return nil }
        self.display = display
        self.numbers = numbers
        self.prerelease = prerelease
    }

    /// The version without build metadata, which never affects precedence.
    var withoutBuildMetadata: String { String(display.split(separator: "+", maxSplits: 1).first ?? "") }

    static func == (lhs: Self, rhs: Self) -> Bool { !(lhs < rhs) && !(rhs < lhs) }

    static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.numbers != rhs.numbers { return lhs.numbers.lexicographicallyPrecedes(rhs.numbers) }
        guard let left = lhs.prerelease else { return false }
        guard let right = rhs.prerelease else { return true }
        return left.lexicographicallyPrecedes(right, by: Self.identifierPrecedes)
    }

    private static func identifiers(_ text: Substring) -> [Substring]? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.allSatisfy({ part in
            !part.isEmpty && part.utf8.allSatisfy { byte in
                byte == 45 || (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
            }
        }) else { return nil }
        return parts
    }

    private static func isNumeric(_ text: Substring) -> Bool {
        !text.isEmpty && text.utf8.allSatisfy { (48...57).contains($0) }
    }

    private static func identifierPrecedes(_ left: Substring, _ right: Substring) -> Bool {
        let leftNumeric = isNumeric(left), rightNumeric = isNumeric(right)
        if leftNumeric && rightNumeric {
            let leftDigits = left.drop(while: { $0 == "0" }), rightDigits = right.drop(while: { $0 == "0" })
            if leftDigits.count != rightDigits.count { return leftDigits.count < rightDigits.count }
            return leftDigits < rightDigits
        }
        if leftNumeric != rightNumeric { return leftNumeric }
        return left < right
    }
}

/// Checks the public release feed and exposes a notice. It never downloads or installs an update.
@MainActor
@Observable
final class FlayerUpdateChecker {
    struct Release: Equatable, Sendable {
        var version: String { parsedVersion.display }
        let pageURL: URL
        let publishedAt: Date
        /// The beginning of the release body, for display as plain text.
        let notes: String
        fileprivate let parsedVersion: FlayerReleaseVersion
    }

    enum Failure: Error, Equatable, Sendable {
        case offline, rateLimited, noPublicRelease, repositoryUnavailable
        case invalidResponse, responseTooLarge, invalidRunningVersion, disabled

        var message: String {
            switch self {
            case .offline: FL("网络连接失败")
            case .rateLimited: FL("更新检查请求过于频繁，请稍后再试")
            case .noPublicRelease: FL("未找到 Flayer 的公开发行版")
            case .repositoryUnavailable: FL("暂时无法访问 Flayer 的发行仓库")
            case .invalidResponse: FL("服务器返回了无法识别的响应")
            case .responseTooLarge: FL("下载内容超过允许的大小")
            case .invalidRunningVersion: FL("无法识别当前 Flayer 的版本")
            case .disabled: FL("当前模式下无法检查更新")
            }
        }
    }

    enum Result: Equatable, Sendable {
        case upToDate
        case newerAvailable(Release)
        case couldNotCheck(Failure)

        var message: String {
            switch self {
            case .upToDate: FL("已是最新版本")
            case .newerAvailable(let release): FL("发现 Flayer 新版本 \(release.version)")
            case .couldNotCheck(let failure): failure.message
            }
        }
    }

    enum Labels {
        static var check: String { FL("检查更新") }
        static var automaticCheck: String { FL("自动检查 Flayer 更新") }
        static var checking: String { FL("正在检查 Flayer 更新") }
        static var releasePage: String { FL("查看发行页面") }
        static var releaseNotes: String { FL("更新说明") }
    }

    struct Schedule {
        var automaticEnabled: Bool
        var lastCheck: Date?
        var lastAnnouncedVersion: String?
    }

    struct Response: Sendable {
        let statusCode: Int
        var data: Data = Data()
        var remainingRateLimit: String? = nil
        var retryAfter: String? = nil
    }

    typealias Transport = @Sendable (URLRequest, Int) async throws -> Response

    static let shared = FlayerUpdateChecker(
        readSchedule: {
            let preferences = FlayerPreferencesStore.shared.value
            return Schedule(automaticEnabled: preferences.appUpdateWeeklyCheck, lastCheck: preferences.appUpdateLastCheck,
                            lastAnnouncedVersion: preferences.appUpdateLastAnnouncedVersion)
        },
        recordCheck: { FlayerPreferencesStore.shared.value.appUpdateLastCheck = $0 },
        recordAnnouncement: { FlayerPreferencesStore.shared.value.appUpdateLastAnnouncedVersion = $0 })

    nonisolated static let endpoint = URL(string: "https://api.github.com/repos/007xf/Flayer/releases/latest")!
    nonisolated static let maximumResponseBytes = 256 * 1024
    nonisolated static let maximumNotesScalars = 1_200
    static let automaticInterval: TimeInterval = 7 * 24 * 60 * 60

    private(set) var isChecking = false
    private(set) var pendingAutomaticNotice: Release?

    @ObservationIgnored private let runningVersion: FlayerReleaseVersion?
    @ObservationIgnored private let readSchedule: () -> Schedule
    @ObservationIgnored private let recordCheck: (Date) -> Void
    @ObservationIgnored private let recordAnnouncement: (String) -> Void
    @ObservationIgnored private let clock: () -> Date
    @ObservationIgnored private let isUITest: () -> Bool
    @ObservationIgnored private let isSnapshot: () -> Bool
    @ObservationIgnored private let transport: Transport
    @ObservationIgnored private var inFlight: Task<Result, Never>?

    init(runningVersion: String? = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
         readSchedule: @escaping () -> Schedule,
         recordCheck: @escaping (Date) -> Void,
         recordAnnouncement: @escaping (String) -> Void,
         clock: @escaping () -> Date = { Date() },
         isUITest: @escaping () -> Bool = { FlayerUITestEnvironment.requested },
         isSnapshot: @escaping () -> Bool = { FlayerSnapshotMode.isActive },
         transport: @escaping Transport = { try await FlayerUpdateChecker.githubTransport($0, maximumBytes: $1) }) {
        self.runningVersion = runningVersion.flatMap(FlayerReleaseVersion.init)
        self.readSchedule = readSchedule
        self.recordCheck = recordCheck
        self.recordAnnouncement = recordAnnouncement
        self.clock = clock
        self.isUITest = isUITest
        self.isSnapshot = isSnapshot
        self.transport = transport
    }

    /// Manual requests bypass the automatic preference and the interval. A request
    /// already underway is shared with the caller.
    func checkManually() async -> Result {
        guard !isUITest(), !isSnapshot() else { return .couldNotCheck(.disabled) }
        let result = await check(at: clock())
        // The user has now been told about this version, so no later automatic notice repeats it.
        if case .newerAvailable(let release) = result, !isUITest(), !isSnapshot() {
            if isUnannounced(release, lastVersion: readSchedule().lastAnnouncedVersion) {
                recordAnnouncement(release.parsedVersion.withoutBuildMetadata)
            }
            if let pending = pendingAutomaticNotice, !(release.parsedVersion < pending.parsedVersion) {
                pendingAutomaticNotice = nil
            }
        }
        return result
    }

    /// Call on launch and activation. A started check (including a manual one or
    /// one that fails) starts the seven-day interval. Nil means no check ran.
    @discardableResult
    func checkAutomaticallyIfDue() async -> Result? {
        guard !isUITest(), !isSnapshot(), inFlight == nil else { return nil }
        let schedule = readSchedule()
        guard schedule.automaticEnabled else { return nil }
        let now = clock()
        if let lastCheck = schedule.lastCheck, now.timeIntervalSince(lastCheck) < Self.automaticInterval { return nil }
        let result = await check(at: now)
        guard case .newerAvailable(let release) = result, !isUITest(), !isSnapshot() else { return result }
        let current = readSchedule()
        if current.automaticEnabled, isUnannounced(release, lastVersion: current.lastAnnouncedVersion),
           pendingAutomaticNotice.map({ $0.parsedVersion < release.parsedVersion }) ?? true {
            pendingAutomaticNotice = release
        }
        return result
    }

    /// Call when presenting the notice. Retaining an unconsumed notice lets a
    /// presentation surface attach after the launch-time check has completed.
    func takeAutomaticNotice() -> Release? {
        guard !isUITest(), !isSnapshot(), let release = pendingAutomaticNotice else { return nil }
        pendingAutomaticNotice = nil
        guard isUnannounced(release, lastVersion: readSchedule().lastAnnouncedVersion) else { return nil }
        recordAnnouncement(release.parsedVersion.withoutBuildMetadata)
        return release
    }

    private func isUnannounced(_ release: Release, lastVersion: String?) -> Bool {
        guard let lastVersion = lastVersion.flatMap(FlayerReleaseVersion.init) else { return true }
        return lastVersion < release.parsedVersion
    }

    private func check(at date: Date) async -> Result {
        if let inFlight { return await inFlight.value }
        guard let runningVersion else { return .couldNotCheck(.invalidRunningVersion) }
        let transport = self.transport
        let task = Task { await Self.fetch(runningVersion: runningVersion, transport: transport) }
        inFlight = task
        isChecking = true
        recordCheck(date)
        let result = await task.value
        inFlight = nil
        isChecking = false
        return result
    }

    private nonisolated static func fetch(runningVersion: FlayerReleaseVersion, transport: Transport) async -> Result {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("Flayer/\(runningVersion.display)", forHTTPHeaderField: "User-Agent")
        // Suppress the OS's preferred language list with a generic language range.
        request.setValue("*", forHTTPHeaderField: "Accept-Language")
        do {
            let response = try await transport(request, maximumResponseBytes)
            switch response.statusCode {
            case 404: return .couldNotCheck(.noPublicRelease)
            case 429: return .couldNotCheck(.rateLimited)
            case 403 where response.remainingRateLimit == "0" || response.retryAfter != nil:
                return .couldNotCheck(.rateLimited)
            case 200:
                let release = try parse(response.data)
                return runningVersion < release.parsedVersion ? .newerAvailable(release) : .upToDate
            default: return .couldNotCheck(.repositoryUnavailable)
            }
        } catch let failure as Failure {
            return .couldNotCheck(failure)
        } catch let error as BoundedHTTPTransfer.TransferError {
            switch error {
            case .tooLarge: return .couldNotCheck(.responseTooLarge)
            case .redirectRefused: return .couldNotCheck(.repositoryUnavailable)
            case .invalidResponse: return .couldNotCheck(.invalidResponse)
            default: return .couldNotCheck(.offline)
            }
        } catch {
            return .couldNotCheck(.offline)
        }
    }

    private nonisolated static func githubTransport(_ request: URLRequest, maximumBytes: Int) async throws -> Response {
        let configuration = BoundedHTTPTransfer.hardenedConfiguration(timeout: 15)
        configuration.timeoutIntervalForResource = 30
        let transfer = BoundedHTTPTransfer(configuration: configuration, maximumBytes: maximumBytes, redirects: .refuse)
        let response = try await transfer.run(request)
        return Response(statusCode: response.http.statusCode, data: response.data,
                        remainingRateLimit: response.http.value(forHTTPHeaderField: "X-RateLimit-Remaining"),
                        retryAfter: response.http.value(forHTTPHeaderField: "Retry-After"))
    }

    private struct Payload: Decodable {
        let tag_name: String
        let html_url: String
        let published_at: Date
        let body: String?
    }

    private nonisolated static func parse(_ data: Data) throws -> Release {
        guard data.count <= maximumResponseBytes else { throw Failure.responseTooLarge }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let payload = try? decoder.decode(Payload.self, from: data),
              let version = FlayerReleaseVersion(payload.tag_name),
              let page = releasePage(payload.html_url) else { throw Failure.invalidResponse }
        var notes = ""
        for scalar in (payload.body ?? "").unicodeScalars.prefix(maximumNotesScalars) {
            if !CharacterSet.controlCharacters.contains(scalar) || scalar == "\n" || scalar == "\t" {
                notes.unicodeScalars.append(scalar)
            }
        }
        return Release(pageURL: page, publishedAt: payload.published_at, notes: notes, parsedVersion: version)
    }

    private nonisolated static func releasePage(_ address: String) -> URL? {
        guard let url = URL(string: address, encodingInvalidCharacters: false),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https", parts.host?.lowercased() == "github.com",
              parts.user == nil, parts.password == nil, parts.port == nil, parts.query == nil, parts.fragment == nil else { return nil }
        let path = parts.percentEncodedPath.lowercased()
        let repository = "/007xf/flayer"
        guard path == repository || path.hasPrefix(repository + "/") else { return nil }
        for component in path.split(separator: "/") {
            guard let decoded = component.removingPercentEncoding, decoded != ".", decoded != "..",
                  !decoded.contains("/"), !decoded.contains("\\"), !decoded.contains("%"),
                  !decoded.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        }
        return url
    }
}

extension FlayerUpdateChecker.Release {
    /// A release value for the interface's fixtures and tests. Nil when `version` is not a release version.
    init?(version: String, pageURL: URL, publishedAt: Date, notes: String) {
        guard let parsed = FlayerReleaseVersion(version) else { return nil }
        self.init(pageURL: pageURL, publishedAt: publishedAt, notes: notes, parsedVersion: parsed)
    }
}
