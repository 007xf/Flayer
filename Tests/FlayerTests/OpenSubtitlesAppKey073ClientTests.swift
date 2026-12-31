import Foundation
import os
import Testing
@testable import Flayer

/// Records value reads separately from Keychain-style attribute probes.
final class Osub073Vault: TranslationCredentialStoring, Sendable {
    struct Record: Sendable {
        var values: [String: String]
        var reads: [String] = [], probes: [String] = [], writes: [String] = []
        var refuseDelete = false
    }
    let record: OSAllocatedUnfairLock<Record>
    init(key: String? = nil, token: String? = nil, refuseDelete: Bool = false) {
        var values: [String: String] = [:]
        values[Osub073.keySlot] = key; values[Osub073.tokenSlot] = token
        record = .init(initialState: Record(values: values, refuseDelete: refuseDelete))
    }
    func token(for account: String) throws -> String? {
        record.withLock { $0.reads.append(account); return $0.values[account] }
    }
    func hasToken(for account: String) -> Bool {
        record.withLock { $0.probes.append(account); return $0.values[account] != nil }
    }
    func setToken(_ token: String?, for account: String) throws {
        try record.withLock {
            $0.writes.append(account)
            if token == nil && $0.refuseDelete { throw OpenSubtitlesRESTError.credentialUnavailable }
            $0.values[account] = token
        }
    }
}

/// Suspends the first app-key preflight inside a replacement login with a scripted search.
private final class Osub073Interleave: TranslationCredentialStoring {
    let vault: Osub073Vault
    var onNextRead: (() async throws -> Void)?
    init(_ vault: Osub073Vault) { self.vault = vault }
    func token(for account: String) throws -> String? { try vault.token(for: account) }
    func tokenForRequest(_ account: String) async throws -> String? {
        let action = onNextRead; onNextRead = nil
        try await action?()
        return try vault.token(for: account)
    }
    func setToken(_ token: String?, for account: String) throws { try vault.setToken(token, for: account) }
}

enum Osub073 {
    static let keySlot = OpenSubtitlesRESTConfiguration().apiKeyAccount
    static let tokenSlot = OpenSubtitlesRESTConfiguration().tokenAccount!
    static var built: String { String(repeating: "Ab3", count: 8) }
    static var saved: String { String(repeating: "Xy6", count: 7) }
    static var token: String { UUID().uuidString }
    static var media: URL { URL(string: "https://example.org")!.appendingPathComponent("时轨之门.mkv") } // l10n-ignore
    static var standard: String { OpenSubtitlesRESTConfiguration().endpoint.host! }
    static var vip: String { "vip-" + standard }
    static let link = "https://subtitles.invalid/file.srt"
    static let empty = Data(#"{"data":[]}"#.utf8)
    static let rows = Data(#"{"data":[{"attributes":{"language":"en","files":[{"file_id":42,"file_name":"时轨之门.srt"}]}}]}"#.utf8) // l10n-ignore
    static func hit(_ id: Int = 42) -> OnlineSubtitleHit {
        .init(id: String(id), language: "en", fileName: "时轨之门.srt", release: "", rating: 0, downloads: 0, format: "srt", downloadID: String(id)) // l10n-ignore
    }
    static func json(_ dict: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: dict) }
    static func keys(_ object: [String: Any], isolated: Bool = false) throws -> MetadataKeyLookup {
        let data = try json(object)
        return .init(store: .init(Osub073Vault()), bundleResource: { data }, isolated: isolated)
    }
    static func service(_ vault: Osub073Vault, builtIn: Bool = true, isolated: Bool = false,
                        now: @escaping () -> Date = Date.init) throws -> OpenSubtitlesRESTClient {
        let lookup = try keys(builtIn ? ["format": 1, "opensubtitles": built] : ["format": 1])
        return try .init(credentials: vault, session: .init(configuration: DriveStubProtocol.configuration),
                         allowedDownloadHosts: ["subtitles.invalid"], keys: lookup, isolated: isolated, now: now)
    }
}

@Suite struct OpenSubtitlesAppKey073LookupTests {
    @Test func resetCopyUsesTheAppClockTodayAndTheAppDateOnAnotherDay() throws {
        let today = Calendar.current.startOfDay(for: Date())
        let tomorrow = try #require(Calendar.current.date(byAdding: .day, value: 1, to: today))
        #expect(OpenSubtitlesRESTError.quotaExceeded(today).localizedDescription == FL("下载额度已用完，将在 \(FlayerFileFacts.clock(today)) 恢复。"))
        #expect(OpenSubtitlesRESTError.quotaExceeded(tomorrow).localizedDescription == FL("下载额度已用完，将在 \(FlayerFileFacts.date(tomorrow)) 恢复。"))
        #expect(OpenSubtitlesRESTError.quotaExceeded(nil).localizedDescription == FL("下载额度已用完，请稍后再试。"))
        #expect(OpenSubtitlesRESTError.rateLimited.localizedDescription == FL("请求过快，请稍后再试。"))
    }

    @Test func providersAreValidatedIndependentlyWithExactLengthAndCase() throws {
        let tmdb = String(repeating: "a1", count: 16)
        for length in [19, 20, 64, 65] {
            let value = String(repeating: "a", count: length - 2) + "7Z"
            let keys = try Osub073.keys(["format": 1, "tmdb": tmdb.uppercased(), "opensubtitles": " \t" + value + "\n"])
            #expect(keys.builtInOpenSubtitlesKey()?.reveal() == ((20...64).contains(length) ? value : nil))
            #expect(keys.tmdbKey()?.secret.reveal() == tmdb)
        }
        for bad in [Osub073.built + "-", "é" + Osub073.built, Osub073.built + " " + Osub073.built] {
            let keys = try Osub073.keys(["format": 1, "tmdb": tmdb, "opensubtitles": bad])
            #expect(keys.builtInOpenSubtitlesKey() == nil && keys.tmdbKey() != nil)
        }
        let old = try Osub073.keys(["format": 1, "tmdb": tmdb])
        #expect(old.tmdbKey() != nil && old.builtInOpenSubtitlesKey() == nil)
        let other = try Osub073.keys(["format": 1, "tmdb": 12, "opensubtitles": Osub073.built])
        #expect(other.tmdbKey() == nil && other.builtInOpenSubtitlesKey() != nil)
        for input: [String: Any] in [["format": 2, "opensubtitles": Osub073.built],
                                      ["format": 1, "extra": String(repeating: " ", count: 4096), "opensubtitles": Osub073.built]] {
            #expect(try Osub073.keys(input).builtInOpenSubtitlesKey() == nil)
        }
    }
}

extension DriveStubSerial {
    @Suite(.serialized) struct OpenSubtitlesAppKey073ClientTests {
        @Test func allFourOperationsPreferTheApplicationKeyWithoutReadingOrMutatingTheSavedValue() async throws {
            let vault = Osub073Vault(key: Osub073.saved), client = try Osub073.service(vault), token = Osub073.token
            let login = try Osub073.json(["token": token, "base_url": Osub073.standard])
            let download = try Osub073.json(["link": Osub073.link, "remaining": 0])
            DriveStubProtocol.install(answers: [.init(body: login), .init(body: Osub073.rows), .init(body: download),
                                                .init(body: Data([1])), .init()])
            #expect(client.keyStatus == .init(source: .builtIn, hasSavedKey: true))
            _ = try await client.login(username: "fixture", password: Osub073.token)
            let hits = try await client.search(mediaURL: Osub073.media)
            let item = try #require(hits.first)
            let file = try await client.downloadDetails(item)
            try await client.logout()
            let requests = DriveStubProtocol.requests
            try #require(requests.count == 5)
            #expect(requests.map { $0.url?.lastPathComponent } == ["login", "subtitles", "download", "file.srt", "logout"])
            // The service documents */* for every API request, including JSON GET and DELETE.
            let acceptsAny = [0, 1, 2, 4].allSatisfy {
                requests[$0].value(forHTTPHeaderField: "Accept") == "*/*"
                    && requests[$0].value(forHTTPHeaderField: "Content-Type") == "application/json"
            }
            #expect(acceptsAny)
            let correctKeys = [0, 1, 2, 4].allSatisfy { requests[$0].value(forHTTPHeaderField: "Api-Key") == Osub073.built }
            let cleanLink = ["Api-Key", "Authorization"].allSatisfy { requests[3].value(forHTTPHeaderField: $0) == nil }
            #expect(correctKeys && cleanLink && file.remaining == 0 && file.data == Data([1]))
            let untouched = vault.record.withLock {
                !$0.reads.contains(Osub073.keySlot) && !$0.writes.contains(Osub073.keySlot) && $0.values[Osub073.keySlot] == Osub073.saved
            }
            #expect(untouched)
            let fallback = try Osub073.service(vault, builtIn: false)
            #expect(fallback.keyStatus == .init(source: .saved, hasSavedKey: true))
            DriveStubProtocol.install(answers: [.init(body: Osub073.empty)])
            _ = try await fallback.search(mediaURL: Osub073.media)
            let usedSaved = DriveStubProtocol.requests.first?.value(forHTTPHeaderField: "Api-Key") == Osub073.saved
            #expect(usedSaved)
            try fallback.saveAPIKey(nil)
            #expect(fallback.keyStatus == .init(source: nil, hasSavedKey: false))
        }

        @Test func ambientSessionHeadersNeverReappearOnTheAnonymousGetOrSignedLink() async throws {
            let config = DriveStubProtocol.configuration
            config.httpAdditionalHeaders = ["Authorization": "Bearer " + Osub073.token, "Api-Key": Osub073.saved]
            let transport = URLSession(configuration: config)
            defer { transport.finishTasksAndInvalidate() }
            let c = try OpenSubtitlesRESTClient(credentials: Osub073Vault(token: Osub073.token), session: transport,
                                                allowedDownloadHosts: ["subtitles.invalid"],
                                                keys: Osub073.keys(["format": 1, "opensubtitles": Osub073.built]))
            let link = try Osub073.json(["link": Osub073.link])
            DriveStubProtocol.install(answers: [.init(status: 401), .init(body: Osub073.rows), .init(body: link), .init(body: Data([1]))])
            let hits = try await c.search(mediaURL: Osub073.media)
            _ = try await c.download(try #require(hits.first))
            let req = DriveStubProtocol.requests
            try #require(req.count == 4)
            let anonymous = req[1...].allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == nil }
            let applicationOnly = req[1].value(forHTTPHeaderField: "Api-Key") == Osub073.built
                && req[3].value(forHTTPHeaderField: "Api-Key") == nil
            #expect(anonymous && applicationOnly)
        }

        @Test func expiredVIPSearchRepeatsOnlyOnceAnonymouslyAtStandardEvenOnDeleteFailure() async throws {
            for failsDelete in [false, true] {
                let vault = Osub073Vault(refuseDelete: failsDelete)
                let c = try Osub073.service(vault)
                let login = try Osub073.json(["token": Osub073.token, "base_url": Osub073.vip])
                DriveStubProtocol.install(answers: [.init(body: login), .init(status: 401), .init(body: Osub073.rows), .init(body: Osub073.empty)])
                _ = try await c.login(username: "fixture", password: Osub073.token)
                let result = try await c.searchDetails(mediaURL: Osub073.media, languages: ["en"])
                #expect(result.hits.map(\.id) == ["42"] && result.signInExpired && !c.hasLoginToken)
                // In particular a failed delete cannot cause a loop on the next click.
                _ = try await c.search(mediaURL: Osub073.media, languages: ["en"])
                let requests = DriveStubProtocol.requests
                try #require(requests.count == 4)
                #expect(requests[1].url?.host == Osub073.vip)
                #expect(requests[2].url?.host == Osub073.standard && requests[2].url?.query == requests[1].url?.query)
                #expect(requests[2].httpMethod == "GET" && requests[3].url?.host == Osub073.standard)
                let bearerOnlyOnFirst = requests[1].value(forHTTPHeaderField: "Authorization") != nil
                    && requests[2...].allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == nil }
                #expect(bearerOnlyOnFirst)
                #expect(vault.record.withLock { ($0.values[Osub073.tokenSlot] != nil) == failsDelete && $0.writes == [Osub073.tokenSlot, Osub073.tokenSlot] })
            }
        }

        @Test func a401AlreadyInFlightCannotEraseANewerSignIn() async throws {
            let backend = Osub073RecordingBackend()
            let store = TranslationCredentialStore(service: "org.flayer.tests." + UUID().uuidString, backend: backend)
            let keys = try Osub073.keys(["format": 1, "opensubtitles": Osub073.built])
            let c = try OpenSubtitlesRESTClient(credentials: store, session: .init(configuration: DriveStubProtocol.configuration), keys: keys)
            try c.saveLoginToken(Osub073.token)
            let fresh = Osub073.token, calls = OSAllocatedUnfairLock(initialState: 0)
            DriveStubProtocol.install { _ in
                let n = calls.withLock { $0 += 1; return $0 }
                if n == 1 {
                    // The settings client and panel use different clients sharing this exact vault slot.
                    do { try OpenSubtitlesRESTClient(credentials: store, keys: keys).saveLoginToken(fresh) }
                    catch { Issue.record("failed to publish fixture sign-in") }
                    return .init(status: 401)
                }
                return .init(body: Osub073.empty)
            }
            var notices = 0
            let result = try await c.searchDetails(mediaURL: Osub073.media, languages: [], onExpiry: { notices += 1 })
            #expect(!result.signInExpired && notices == 0 && c.hasLoginToken && calls.withLock { $0 } == 2)
            let retained = try store.token(for: Osub073.tokenSlot) == fresh
            #expect(retained)
        }

        @Test func expiryOfTheInstalledBearerDoesNotCancelAReplacementLoginAlreadyInFlight() async throws {
            let vault = Osub073Vault(key: Osub073.saved, token: Osub073.token), hook = Osub073Interleave(vault)
            let c = try OpenSubtitlesRESTClient(credentials: hook, session: .init(configuration: DriveStubProtocol.configuration),
                                                keys: Osub073.keys(["format": 1]))
            let replacement = Osub073.token, login = try Osub073.json(["token": replacement])
            DriveStubProtocol.install(answers: [.init(status: 401), .init(body: Osub073.empty), .init(body: login)])
            hook.onNextRead = {
                let stale = try await c.searchDetails(mediaURL: Osub073.media, languages: [])
                #expect(stale.signInExpired)
            }
            _ = try await c.login(username: "fixture", password: Osub073.token)
            let installed = vault.record.withLock { $0.values[Osub073.tokenSlot] == replacement }
            #expect(installed && c.hasLoginToken && DriveStubProtocol.requests.count == 3)
        }

        @Test func nonExpiredRefusalsDoNotDeleteOrRepeatAndUseTheRightKeyGuidance() async throws {
            for builtin in [true, false] {
                for (status, signedIn) in [(401, false), (403, false), (403, true), (406, true), (429, true)] {
                    let vault = Osub073Vault(key: Osub073.saved, token: signedIn ? Osub073.token : nil)
                    let c = try Osub073.service(vault, builtIn: builtin)
                    DriveStubProtocol.install(answers: [.init(status: status)])
                    let expected: OpenSubtitlesRESTError = switch status {
                    case 406: .http(406)
                    case 429: .rateLimited
                    default: builtin ? .applicationRejected : .unauthorized
                    }
                    await #expect(throws: expected) { try await c.search(mediaURL: Osub073.media) }
                    #expect(c.hasLoginToken == signedIn && vault.record.withLock { $0.writes.isEmpty })
                    #expect(DriveStubProtocol.requests.count == 1)
                }
            }
        }

        @Test func expiredDownloadIsNotResentAndFailedAnonymousSearchKeepsItsOwnError() async throws {
            let vault = Osub073Vault(token: Osub073.token), c = try Osub073.service(vault)
            DriveStubProtocol.install(answers: [.init(status: 401)])
            await #expect(throws: OpenSubtitlesRESTError.signInExpired) { try await c.download(Osub073.hit()) }
            #expect(!c.hasLoginToken && DriveStubProtocol.requests.count == 1)
            try c.saveLoginToken(Osub073.token)
            DriveStubProtocol.install(answers: [.init(status: 401), .init(status: 401)])
            await #expect(throws: OpenSubtitlesRESTError.applicationRejected) { try await c.search(mediaURL: Osub073.media) }
            #expect(!c.hasLoginToken && DriveStubProtocol.requests.count == 2)
        }

        @Test func signedLinkRefusalsNeitherClearTheUserNorAskAboutABundledKey() async throws {
            let link = try Osub073.json(["link": Osub073.link])
            for builtIn in [false, true] {
                let c = try Osub073.service(Osub073Vault(key: Osub073.saved, token: Osub073.token), builtIn: builtIn)
                for status in [401, 403] {
                    DriveStubProtocol.install(answers: [.init(body: link), .init(status: status)])
                    let expected: OpenSubtitlesRESTError = builtIn ? .applicationRejected : .unauthorized
                    await #expect(throws: expected) { try await c.download(Osub073.hit()) }
                    #expect(c.hasLoginToken && DriveStubProtocol.requests.count == 2)
                    let bare = DriveStubProtocol.requests.last?.value(forHTTPHeaderField: "Authorization") == nil
                        && DriveStubProtocol.requests.last?.value(forHTTPHeaderField: "Api-Key") == nil
                    #expect(bare)
                }
            }
        }

        @Test func onlyDownloadPostDecodesBoundedQuotaResetAndRemaining() async throws {
            let now = Date(timeIntervalSince1970: 1_700_000_000)
            let c = try Osub073.service(Osub073Vault(), now: { now })
            let format = ISO8601DateFormatter(), future = now.addingTimeInterval(120)
            let plain = format.string(from: future)
            format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let fractional = format.string(from: future.addingTimeInterval(0.25))
            for (raw, expected) in [(plain, Optional(future)), (fractional, future.addingTimeInterval(0.25)),
                                    (format.string(from: now.addingTimeInterval(48 * 3600)), now.addingTimeInterval(48 * 3600)),
                                    (format.string(from: now.addingTimeInterval(48 * 3600 + 1)), nil),
                                    (format.string(from: now.addingTimeInterval(-1)), nil), ("not-a-date", nil), (plain + " trailing", nil), ("", nil)] {
                let data = try Osub073.json(["reset_time": "private server text", "reset_time_utc": raw])
                DriveStubProtocol.install(answers: [.init(status: 406, body: data)])
                await #expect(throws: OpenSubtitlesRESTError.quotaExceeded(expected)) { try await c.download(Osub073.hit()) }
                #expect(DriveStubProtocol.requests.count == 1)
            }
            for remaining: Any in [4, 0, -1, NSNull(), true, 1.5] {
                let data = try Osub073.json(["link": Osub073.link, "remaining": remaining, "reset_time_utc": fractional])
                DriveStubProtocol.install(answers: [.init(body: data), .init(body: Data([7]))])
                let file = try await c.downloadDetails(Osub073.hit())
                let expected: Int? = (remaining is Bool) ? nil : (remaining as? Int).flatMap { $0 < 0 ? nil : $0 }
                #expect(file.remaining == expected && file.data == Data([7]) && file.resetTime == future.addingTimeInterval(0.25))
            }
            DriveStubProtocol.install(answers: [.init(body: try Osub073.json(["link": Osub073.link])), .init(status: 406)])
            await #expect(throws: OpenSubtitlesRESTError.http(406)) { try await c.download(Osub073.hit()) }
            #expect(DriveStubProtocol.requests.count == 2)
        }
    }
}
