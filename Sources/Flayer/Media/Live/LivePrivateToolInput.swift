import Foundation

/// URL/config inputs live in a private 0700 temporary directory and 0600 files,
/// and never appear in the child argument vector. The owner removes them on exit.
public final class LivePrivateToolInput: @unchecked Sendable {
    public let arguments: [String]
    public let directory: URL
    /// `browserCookies` (yt-dlp only, YouTube addresses only) makes the helper read that browser's cookie store itself; the
    /// invocation then carries none of Flayer's own cookies. The value is a browser name, never a path or a profile.
    public init(provider: LiveProvider, url: URL, cookies: [HTTPCookie] = [], twitchCodecs: String? = nil, jsRuntime: URL? = nil,
                browserCookies: YtDlpBrowser? = nil) throws {
        _ = try LiveURLPolicy.validatedURL(url.absoluteString)
        let browser = provider == .ytDLP && GoogleBrowserLogin.appliesTo(url) ? browserCookies : nil
        let jarCookies = browser == nil ? cookies : []
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-live-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do {
            let file = directory.appendingPathComponent(provider == .streamlink ? "request.conf" : "request.urls")
            let content: String
            var invocation: [String]
            switch provider {
            case .streamlink:
                content = "url=" + url.absoluteString + "\n"
                invocation = LiveResolver.arguments(for: provider, requestFile: file, twitchCodecs: twitchCodecs)
            case .ytDLP:
                content = url.absoluteString + "\n"
                invocation = LiveResolver.arguments(for: provider, requestFile: file, jsRuntime: jsRuntime, includeWarnings: browser != nil)
            case .direct: throw LiveResolverError.invalidResponse(.direct)
            }
            if let browser { invocation += GoogleBrowserLogin.arguments(browser: browser) }
            if !jarCookies.isEmpty {
                let jar = directory.appendingPathComponent("cookies.txt")
                var lines = ["# Netscape HTTP Cookie File"]
                for cookie in jarCookies {
                    let fields = [cookie.domain, cookie.domain.hasPrefix(".") ? "TRUE" : "FALSE", cookie.path,
                                  cookie.isSecure ? "TRUE" : "FALSE", String(Int(cookie.expiresDate?.timeIntervalSince1970 ?? 0)), cookie.name, cookie.value]
                    guard fields.allSatisfy({ !$0.contains(where: { "\t\r\n\0".contains($0) }) }) else { continue }
                    lines.append(fields.joined(separator: "\t"))
                }
                guard FileManager.default.createFile(atPath: jar.path, contents: Data((lines.joined(separator: "\n") + "\n").utf8), attributes: [.posixPermissions: 0o600]) else {
                    throw NativeLiveError(.permissionDenied, FL("无法创建直播解析的私有会话输入"))
                }
                invocation += provider == .streamlink ? ["--http-cookies-file", jar.path] : ["--cookies", jar.path]
            }
            arguments = invocation
            guard FileManager.default.createFile(atPath: file.path, contents: Data(content.utf8), attributes: [.posixPermissions: 0o600]) else {
                throw NativeLiveError(.permissionDenied, FL("无法创建直播解析的私有临时输入"))
            }
        } catch { try? FileManager.default.removeItem(at: directory); throw error }
    }
    public func cleanup() { try? FileManager.default.removeItem(at: directory) }
    deinit { cleanup() }
}
