import Darwin
import Foundation

enum BrowserCookieImportSkipReason: String, Codable, Equatable, Sendable {
    case youtubeAtPlayback, sharedAccountDomain, existingSignIn
}

enum BrowserCookieImportPlatformResult: Codable, Equatable, Sendable {
    case imported(count: Int, state: AccountSignIn)
    case notSignedIn
    case skipped(BrowserCookieImportSkipReason)
}

struct BrowserCookieImportReport: Equatable, Sendable {
    let platforms: [String: BrowserCookieImportPlatformResult]
    let hasYouTubeCookies: Bool
    let readAt: Date
    /// The helper reported cookies it could not decrypt but still wrote a valid dump. The import went ahead.
    var hasDecryptionWarning = false
}

enum BrowserCookieImportFailure: Error, Equatable, Sendable {
    case resolverUnavailable, cookieStoreUnreadable(BrowserCookieReadFailure), timedOut
    case privateInputUnavailable, unreadableDump, helperFailed
}

@MainActor
protocol BrowserCookieImportStore: AnyObject {
    /// Writes into the platform's own login store. Zero means its current sign-in was preserved.
    func storeBrowserCookies(_ cookies: [HTTPCookie], for platform: LoginPlatform, now: Date) async -> Int
    func synchronizeCookies(platformID: String) async
    func signInState(for platform: LoginPlatform) async -> AccountSignIn
}

struct BrowserCookieImport: Sendable {
    private typealias Run = @Sendable (URL, [String], TimeInterval, URL) async throws -> LiveToolOutput

    private let executable: URL?
    private let temporaryRoot: URL
    private let now: @Sendable () -> Date
    private let isBrowserInstalled: @Sendable (YtDlpBrowser) -> Bool
    private let run: Run

    init() {
        self.init(executable: BackendToolLocator.bundledExecutable("yt-dlp"),
                  temporaryRoot: FileManager.default.temporaryDirectory, now: { Date() },
                  isBrowserInstalled: { DefaultBrowser.applicationURL(for: $0) != nil },
                  run: { executable, arguments, timeout, directory in
                      try await LiveProcessRunner().run(executable: executable, arguments: arguments,
                                                        timeout: timeout, privateDirectory: directory)
                  })
    }

    init(executable: URL?, runner: any LiveToolRunning, temporaryRoot: URL, now: @escaping @Sendable () -> Date,
         isBrowserInstalled: @escaping @Sendable (YtDlpBrowser) -> Bool = { _ in true }) {
        self.init(executable: executable, temporaryRoot: temporaryRoot, now: now, isBrowserInstalled: isBrowserInstalled,
                  run: { executable, arguments, timeout, _ in
                      try await runner.run(executable: executable, arguments: arguments, timeout: timeout)
                  })
    }

    private init(executable: URL?, temporaryRoot: URL, now: @escaping @Sendable () -> Date,
                 isBrowserInstalled: @escaping @Sendable (YtDlpBrowser) -> Bool, run: @escaping Run) {
        self.executable = executable
        self.temporaryRoot = temporaryRoot
        self.now = now
        self.isBrowserInstalled = isBrowserInstalled
        self.run = run
    }

    @MainActor
    func read(browser: YtDlpBrowser, into store: any BrowserCookieImportStore) async throws -> BrowserCookieImportReport {
        try Task.checkCancellation()
        let (jar, readAt, hasDecryptionWarning) = try await readJar(browser: browser)
        var results: [String: BrowserCookieImportPlatformResult] = [:]
        for platform in LoginPlatforms.all {
            if platform.usesGoogleSignIn {
                results[platform.id] = .skipped(.youtubeAtPlayback)
                continue
            }
            guard Self.importDomains[platform.id] != nil else {
                results[platform.id] = .skipped(.sharedAccountDomain)
                continue
            }
            let cookies = jar.cookiesByPlatform[platform.id, default: []]
            guard LoginState.evaluate(cookies, platform: platform, now: readAt) != .signedOut else {
                results[platform.id] = .notSignedIn
                continue
            }
            // Once a platform starts writing, complete synchronization before acting on cancellation.
            try Task.checkCancellation()
            let count = await store.storeBrowserCookies(cookies, for: platform, now: readAt)
            guard count > 0 else {
                results[platform.id] = .skipped(.existingSignIn)
                continue
            }
            await store.synchronizeCookies(platformID: platform.id)
            results[platform.id] = .imported(count: count, state: await store.signInState(for: platform))
        }
        try Task.checkCancellation()
        return BrowserCookieImportReport(platforms: results, hasYouTubeCookies: jar.hasYouTubeCookies, readAt: readAt,
                                         hasDecryptionWarning: hasDecryptionWarning)
    }

    static var supportedPlatforms: [LoginPlatform] { LoginPlatforms.all.filter { importDomains[$0.id] != nil } }

    /// This import allow-list is deliberately independent of the playback matcher and login partner domains.
    /// CHZZK's named cookies are Naver account credentials on naver.com. YouTube is resolved directly by its helper.
    private static let importDomains: [String: [String]] = [
        "bilibili": ["bilibili.com"], "douyin": ["douyin.com", "amemv.com"],
        "kuaishou": ["kuaishou.com", "gifshow.com"], "huya": ["huya.com"], "douyu": ["douyu.com"],
        "twitch": ["twitch.tv"], "kick": ["kick.com"], "niconico": ["nicovideo.jp", "niconico.com"],
        "acfun": ["acfun.cn", "acfun.com"], "weibo": ["weibo.com", "weibo.cn"], "tiktok": ["tiktok.com"],
        "soop": ["sooplive.co.kr", "sooplive.com", "afreecatv.com"], "twitcasting": ["twitcasting.tv"],
        "yy": ["yy.com"], "huajiao": ["huajiao.com"]
    ]

    private static let directoryPrefix = "flayer-browser-import-"

    static func sweepAbandonedImports(in temporaryRoot: URL = FileManager.default.temporaryDirectory,
                                      isProcessAlive: (pid_t) -> Bool = { kill($0, 0) == 0 || errno != ESRCH }) {
        let files = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        guard let children = try? files.contentsOfDirectory(at: temporaryRoot, includingPropertiesForKeys: Array(keys)) else { return }
        for child in children where child.lastPathComponent.hasPrefix(directoryPrefix) {
            let name = child.lastPathComponent.dropFirst(directoryPrefix.count).split(separator: "-", maxSplits: 1)
            guard name.count == 2, let ownerPID = pid_t(name[0]), ownerPID > 0,
                  UUID(uuidString: String(name[1])) != nil,
                  let values = try? child.resourceValues(forKeys: keys), values.isDirectory == true,
                  values.isSymbolicLink == false, !isProcessAlive(ownerPID) else { continue }
            // Other running Flayer instances may still be using their own directories.
            try? files.removeItem(at: child)
        }
    }

    private static let emptyJar = Data("# Netscape HTTP Cookie File\n".utf8)
    // yt-dlp can complete the simulated job entirely from this file. Neither placeholder is an argument.
    private static let infoJSON = Data(#"{"id":"x","title":"x","extractor":"generic","extractor_key":"Generic","webpage_url":"http://127.0.0.1:9/x","formats":[{"format_id":"0","url":"http://127.0.0.1:9/x.mp4","ext":"mp4"}]}"#.utf8)

    private func readJar(browser: YtDlpBrowser) async throws -> (ParsedJar, Date, Bool) {
        guard let executable else { throw BrowserCookieImportFailure.resolverUnavailable }
        let files = FileManager.default
        let directory = temporaryRoot.appendingPathComponent("\(Self.directoryPrefix)\(getpid())-\(UUID().uuidString)", isDirectory: true)
        do {
            try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch {
            throw BrowserCookieImportFailure.privateInputUnavailable
        }
        defer { try? files.removeItem(at: directory) }

        let dump = directory.appendingPathComponent("cookies.txt")
        let info = directory.appendingPathComponent("info.json")
        // The bundled writer truncates this file in place, so the dump starts and stays at 0600.
        guard files.createFile(atPath: dump.path, contents: Self.emptyJar, attributes: [.posixPermissions: 0o600]),
              files.createFile(atPath: info.path, contents: Self.infoJSON, attributes: [.posixPermissions: 0o600]) else {
            throw BrowserCookieImportFailure.privateInputUnavailable
        }
        let arguments = ["--ignore-config", "--no-plugin-dirs", "--no-cache-dir"]
            + GoogleBrowserLogin.arguments(browser: browser)
            + ["--cookies", dump.path, "--simulate", "--load-info-json", info.path]
        let output: LiveToolOutput
        do {
            try Task.checkCancellation()
            output = try await run(executable, arguments, 25, directory)
            try Task.checkCancellation()
        } catch is CancellationError {
            throw CancellationError()
        } catch LiveResolverError.cancelled {
            throw CancellationError()
        } catch LiveResolverError.timedOut {
            throw BrowserCookieImportFailure.timedOut
        } catch LiveResolverError.launchFailed {
            throw BrowserCookieImportFailure.resolverUnavailable
        } catch {
            throw BrowserCookieImportFailure.helperFailed
        }
        var decryptionWarning = false
        if let failure = BrowserCookieReadFailure.classify(browser: browser, stdout: output.stdout, stderr: output.stderr) {
            switch failure {
            case .profileMissing, .safariStoreMissing:
                throw BrowserCookieImportFailure.cookieStoreUnreadable(isBrowserInstalled(browser) ? failure : .browserNotInstalled)
            case .decryptionFailed where output.exitCode == 0:
                // A few undecryptable cookies do not invalidate the rest of a complete dump. Without a valid dump this still fails.
                decryptionWarning = true
            default:
                throw BrowserCookieImportFailure.cookieStoreUnreadable(failure)
            }
        }
        guard output.exitCode == 0 else { throw BrowserCookieImportFailure.helperFailed }
        guard let data = try? Data(contentsOf: dump), data != Self.emptyJar,
              let header = data.firstIndex(of: 0x0A), data[..<header].starts(with: Self.emptyJar.dropLast()) else {
            throw decryptionWarning ? BrowserCookieImportFailure.cookieStoreUnreadable(.decryptionFailed) : BrowserCookieImportFailure.unreadableDump
        }
        let readAt = now()
        return (Self.parse(data, browser: browser, now: readAt), readAt, decryptionWarning)
    }

    struct ParsedJar {
        var cookiesByPlatform: [String: [HTTPCookie]] = [:]
        var hasYouTubeCookies = false
    }

    static func parse(_ data: Data, browser: YtDlpBrowser, now: Date) -> ParsedJar {
        var result = ParsedJar()
        let httpOnlyPrefix = "#HttpOnly_".utf8
        for rawLine in data.split(separator: 0x0A) {
            let line = rawLine.last == 0x0D ? rawLine.dropLast() : rawLine
            let record = line.starts(with: httpOnlyPrefix) ? line.dropFirst(httpOnlyPrefix.count) : line
            guard record.first != 0x23 else { continue }
            let fields = record.split(separator: 0x09, omittingEmptySubsequences: false)
            guard fields.count == 7,
                  let domain = String(bytes: fields[0], encoding: .utf8)?.lowercased(),
                  let includeSubdomains = cookieFlag(fields[1]), includeSubdomains == domain.hasPrefix("."),
                  fields[2].first == 0x2F, fields[2].allSatisfy(isVisibleByte),
                  let secure = cookieFlag(fields[3]),
                  let expires = cookieExpiry(fields[4], browser: browser, now: now),
                  !fields[5].isEmpty, fields[5].allSatisfy(isNameByte) else { continue }
            let host = includeSubdomains ? String(domain.dropFirst()) : domain
            guard isDomain(host) else { continue }
            let name = String(decoding: fields[5], as: UTF8.self)
            if youtubeCookieNames.contains(name),
               ["google.com", "youtube.com"].contains(where: { LiveURLPolicy.matches(host: host, domain: $0) }) {
                result.hasYouTubeCookies = true
            }
            // Values for Google and any other out-of-scope domains are never decoded or retained.
            // Every cookie of a platform's own domains is kept; `LoginState.evaluate` then decides whether the platform is signed in.
            guard let platformID = importPlatform(for: host),
                  let path = String(bytes: fields[2], encoding: .utf8),
                  fields[6].allSatisfy({ isVisibleByte($0) && $0 != 0x3B }),
                  let value = String(bytes: fields[6], encoding: .utf8), LoginState.isCredentialValue(value) else { continue }
            var properties: [HTTPCookiePropertyKey: Any] = [
                .domain: domain, .path: path, .name: name, .value: value, .expires: expires,
                HTTPCookiePropertyKey(rawValue: "HttpOnly"): true
            ]
            if secure { properties[.secure] = true }
            if let cookie = HTTPCookie(properties: properties) {
                result.cookiesByPlatform[platformID, default: []].append(cookie)
            }
        }
        return result
    }

    private static let youtubeCookieNames: Set<String> = {
        guard let platform = LoginPlatforms.platform("youtube"), case .named(let names) = platform.rule else { return [] }
        return names
    }()

    static func importPlatform(for host: String) -> String? {
        importDomains.first { _, domains in domains.contains { LiveURLPolicy.matches(host: host, domain: $0) } }?.key
    }

    private static func cookieFlag(_ field: Data) -> Bool? {
        if field.elementsEqual("TRUE".utf8) { return true }
        if field.elementsEqual("FALSE".utf8) { return false }
        return nil
    }

    private static let sessionLifetime: TimeInterval = 30 * 24 * 60 * 60

    private static func cookieExpiry(_ field: Data, browser: YtDlpBrowser, now: Date) -> Date? {
        let digits: ClosedRange<UInt8> = 0x30...0x39
        guard let first = field.first, let last = field.last, digits.contains(first), digits.contains(last),
              field.allSatisfy({ digits.contains($0) || $0 == 0x2E }),
              let raw = TimeInterval(String(decoding: field, as: UTF8.self)), raw.isFinite else { return nil }
        if raw == 0 { return now.addingTimeInterval(sessionLifetime) }
        let lastUnixSecond = 253_402_300_799.0 // 9999-12-31T23:59:59Z
        // yt-dlp serializes Chromium's `expires_utc` directly: microseconds since 1601, not Unix seconds.
        let seconds = browser.usesKeychainKey && raw > lastUnixSecond ? raw / 1_000_000 - 11_644_473_600 : raw
        guard seconds >= 0, seconds <= lastUnixSecond else { return nil }
        let expires = Date(timeIntervalSince1970: seconds)
        return expires > now ? expires : nil
    }

    private static func isVisibleByte(_ byte: UInt8) -> Bool { byte >= 0x20 && byte != 0x7F }

    private static func isAlphaNumeric(_ byte: UInt8) -> Bool {
        (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
    }

    private static let namePunctuation = Set("!#$%&'*+-.^_`|~".utf8)

    private static func isNameByte(_ byte: UInt8) -> Bool { isAlphaNumeric(byte) || namePunctuation.contains(byte) }

    private static func isDomain(_ host: String) -> Bool {
        host.utf8.split(separator: 0x2E, omittingEmptySubsequences: false).allSatisfy { label in
            !label.isEmpty && label.first != 0x2D && label.last != 0x2D
                && label.allSatisfy { isAlphaNumeric($0) || $0 == 0x2D }
        }
    }
}
