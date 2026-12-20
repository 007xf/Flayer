import AppKit
import Foundation
import os

/// The two endpoints of a service's authorization-code flow.
struct CloudOAuthEndpoints: Sendable, Equatable {
    let authorize: URL
    let token: URL

    /// The official endpoints. Tests replace them with loopback stubs.
    static func official(for service: CloudService) -> CloudOAuthEndpoints {
        switch service {
        case .oneDrive:
            return CloudOAuthEndpoints(authorize: URL(string: "https://login.microsoftonline.com/consumers/oauth2/v2.0/authorize")!,
                                       token: URL(string: "https://login.microsoftonline.com/consumers/oauth2/v2.0/token")!)
        case .googleDrive:
            return CloudOAuthEndpoints(authorize: URL(string: "https://accounts.google.com/o/oauth2/v2/auth")!,
                                       token: URL(string: "https://oauth2.googleapis.com/token")!)
        }
    }
}

/// Opens the authorization address in the system browser. Tests never open one.
protocol CloudBrowserOpening: Sendable {
    /// False when no browser could be opened.
    func open(_ url: URL) async -> Bool
}

struct SystemCloudBrowser: CloudBrowserOpening {
    func open(_ url: URL) async -> Bool { await MainActor.run { NSWorkspace.shared.open(url) } }
}

/// The scopes and fixed parameters of each service's sign-in.
enum CloudScopes {
    static let microsoft = "Files.Read offline_access"
    static let google = "https://www.googleapis.com/auth/drive.file"
}

/// The extra authorization parameters of Google's desktop Picker flow, and reading the picked file identifiers from the redirect.
enum CloudGooglePicker {
    /// Video types asked of the Picker.
    // UNVERIFIED: needs a live account (whether the Picker's `mimetypes` accepts a wildcard such as `video/*`; an explicit list is used).
    static let videoMimeTypes = ["video/mp4", "video/x-matroska", "video/webm", "video/quicktime", "video/x-msvideo", "video/mpeg",
                                 "video/x-ms-wmv", "video/x-flv", "video/3gpp", "video/mp2t", "video/x-m4v", "video/ogg"]

    /// `trigger_onepick=true`, `prompt=consent` and the optional parameters of the documented desktop Picker.
    static func queryItems(allowMultiple: Bool = true, mimeTypes: [String] = videoMimeTypes) -> [URLQueryItem] {
        var items = [URLQueryItem(name: "trigger_onepick", value: "true"), URLQueryItem(name: "prompt", value: "consent")]
        items.append(URLQueryItem(name: "allow_folder_selection", value: "true"))
        if allowMultiple { items.append(URLQueryItem(name: "allow_multiple", value: "true")) }
        if !mimeTypes.isEmpty { items.append(URLQueryItem(name: "mimetypes", value: mimeTypes.joined(separator: ","))) }
        return items
    }

    /// `picked_file_ids` is a comma-separated list.
    static func pickedFileIDs(from parameters: [String: String]) -> [String] {
        var seen: Set<String> = []
        return (parameters["picked_file_ids"] ?? "").split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}

struct CloudSignInResult: Sendable {
    let grant: CloudTokenGrant
    /// The file identifiers the Google Picker returned in the redirect (empty for a plain sign-in and for Microsoft).
    let pickedFileIDs: [String]
}

/// One sign-in: authorization code with PKCE (S256), the system browser, a single-use loopback listener. Run it once; make another
/// for the next sign-in.
///
/// Microsoft: `redirect_uri` is `http://localhost:<port>` (registered as `http://localhost`; the port is ignored when matching, no
/// query string), the listener accepts `127.0.0.1` and `::1`, scopes `Files.Read offline_access`, no client secret.
/// Google: `redirect_uri` is `http://127.0.0.1:<port>`, `code_challenge_method=S256`, `access_type=offline`, scope `drive.file`
/// only, and `client_secret` in the token request when one is configured. For the Picker, `run(extraAuthorizeItems:)` takes
/// `CloudGooglePicker.queryItems()`; the identifiers the redirect carries come back in the result.
final class CloudSignInFlow: @unchecked Sendable {
    let service: CloudService
    private let clientID: String?
    private let clientSecret: String?
    private let endpoints: CloudOAuthEndpoints
    private let browser: any CloudBrowserOpening
    private let clock: CloudClock
    private let timeout: TimeInterval
    private struct State {
        var started = false
        var listener: CloudLoopbackListener?
        var exchange: Task<CloudSignInResult, Error>?
        var cancelRequested = false
    }
    private let shared = OSAllocatedUnfairLock(initialState: State())

    init(service: CloudService, configuration: CloudClientConfiguration, endpoints: CloudOAuthEndpoints? = nil,
         browser: any CloudBrowserOpening = SystemCloudBrowser(), clock: CloudClock = .system,
         timeout: TimeInterval = CloudLoopbackListener.defaultTimeout) {
        self.service = service
        clientID = configuration.clientID(for: service)
        clientSecret = service == .googleDrive ? configuration.googleClientSecret : nil
        self.endpoints = endpoints ?? .official(for: service)
        self.browser = browser; self.clock = clock; self.timeout = timeout
    }

    /// Ends the sign-in at once (the browser tab may stay open; its redirect then finds no listener).
    func cancel() {
        let (listener, exchange) = shared.withLock { state -> (CloudLoopbackListener?, Task<CloudSignInResult, Error>?) in
            state.cancelRequested = true
            return (state.listener, state.exchange)
        }
        listener?.cancel()
        exchange?.cancel()
    }

    /// Runs the whole flow. Throws `CloudSignInFailure` (or `CloudError.notConfigured` when there is no client identifier).
    func run(extraAuthorizeItems: [URLQueryItem] = [], requiresRefreshToken: Bool = true) async throws -> CloudSignInResult {
        guard let clientID else { throw CloudError(.notConfigured, service: service) }
        guard CloudHTTPClient.isHTTPAddress(endpoints.authorize), CloudHTTPClient.isHTTPAddress(endpoints.token) else {
            throw CloudSignInFailure.network
        }
        let pkce = CloudPKCEPair.generate()
        let state = CloudRandom.state()
        let listener = CloudLoopbackListener(expectedState: state, hosts: service == .oneDrive ? .ipv4AndIPv6 : .ipv4, timeout: timeout)
        let started = shared.withLock { state -> Bool in
            guard !state.started, !state.cancelRequested else { return false }
            state.started = true
            state.listener = listener
            return true
        }
        guard started else { throw CloudSignInFailure.cancelled }
        defer {
            listener.cancel()
            shared.withLock { state in
                state.listener = nil
                state.exchange = nil
            }
        }
        return try await withTaskCancellationHandler {
            do {
                let port = try await listener.start()
                try checkCancellation()
                let redirectURI = (service == .oneDrive ? "http://localhost:" : "http://127.0.0.1:") + String(port)
                let url = authorizationURL(clientID: clientID, redirectURI: redirectURI, state: state, challenge: pkce.challenge,
                                           extra: extraAuthorizeItems)
                let opened = await browser.open(url)
                try checkCancellation()
                guard opened else { throw CloudSignInFailure.denied }
                let callback = try await listener.callback()
                if callback.parameters["error"] != nil { throw CloudSignInFailure.denied }
                guard let code = callback.parameters["code"], !code.isEmpty else { throw CloudSignInFailure.denied }
                let picked = service == .googleDrive ? CloudGooglePicker.pickedFileIDs(from: callback.parameters) : []
                let endpoint = CloudTokenEndpoint(service: service, url: endpoints.token, clientID: clientID, clientSecret: clientSecret,
                                                  clock: clock)
                let task = Task { () -> CloudSignInResult in
                    let grant = try await endpoint.exchange(code: code, verifier: pkce.verifier, redirectURI: redirectURI)
                    return CloudSignInResult(grant: grant, pickedFileIDs: picked)
                }
                if shared.withLock({ state -> Bool in state.exchange = task; return state.cancelRequested }) { task.cancel() }
                let result = try await task.value
                try checkCancellation()
                // A new account must be able to refresh. An existing account can check whether its own refresh token may be kept.
                guard !requiresRefreshToken || result.grant.refreshToken != nil else { throw CloudSignInFailure.denied }
                return result
            } catch let failure as CloudSignInFailure {
                throw failure
            } catch is CancellationError {
                throw CloudSignInFailure.cancelled
            } catch let error as CloudError {
                switch error.category {
                case .needsSignIn, .unauthorized, .forbidden, .rejected, .notConfigured: throw CloudSignInFailure.denied
                default: throw CloudSignInFailure.network
                }
            } catch {
                throw CloudSignInFailure.network
            }
        } onCancel: { self.cancel() }
    }

    private func checkCancellation() throws {
        if Task.isCancelled || shared.withLock({ $0.cancelRequested }) { throw CloudSignInFailure.cancelled }
    }

    private func authorizationURL(clientID: String, redirectURI: String, state: String, challenge: String, extra: [URLQueryItem]) -> URL {
        var items = [URLQueryItem(name: "client_id", value: clientID), URLQueryItem(name: "response_type", value: "code"),
                     URLQueryItem(name: "redirect_uri", value: redirectURI)]
        switch service {
        case .oneDrive:
            items.append(URLQueryItem(name: "response_mode", value: "query"))
            items.append(URLQueryItem(name: "scope", value: CloudScopes.microsoft))
        case .googleDrive:
            items.append(URLQueryItem(name: "scope", value: CloudScopes.google))
            items.append(URLQueryItem(name: "access_type", value: "offline"))
        }
        items.append(URLQueryItem(name: "state", value: state))
        items.append(URLQueryItem(name: "code_challenge", value: challenge))
        items.append(URLQueryItem(name: "code_challenge_method", value: CloudPKCEPair.method))
        if service == .googleDrive {
            var allowed: Set<String> = ["trigger_onepick", "prompt", "allow_multiple", "mimetypes", "allow_folder_selection"]
            items += extra.filter { allowed.remove($0.name) != nil }
        }
        var components = URLComponents(url: endpoints.authorize, resolvingAgainstBaseURL: false)!
        // URLComponents leaves "+" and "&" in a value alone; the form encoding is applied by hand.
        components.percentEncodedQuery = items.map { CloudForm.escape($0.name) + "=" + CloudForm.escape($0.value ?? "") }.joined(separator: "&")
        return components.url!
    }
}
