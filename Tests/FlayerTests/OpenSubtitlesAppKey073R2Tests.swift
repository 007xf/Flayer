import Foundation
import os
import Testing
@testable import Flayer

/// Release the first 401 only after both requests have sent the installed bearer.
/// The second 401 waits for the first anonymous GET, proving it arrives after expiry.
private final class Osub073Twin401Protocol: URLProtocol, @unchecked Sendable {
    struct State: Sendable {
        var waiting: [Osub073Twin401Protocol] = []
        var authorized = 0
        var anonymous = 0
    }

    static let script = OSAllocatedUnfairLock(initialState: State())
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard request.httpMethod == "GET", request.url?.lastPathComponent == "subtitles" else { answer(500); return }
        if request.value(forHTTPHeaderField: "Authorization") != nil {
            let first = Self.script.withLock { state -> Osub073Twin401Protocol? in
                state.authorized += 1
                guard state.authorized <= 2 else { return self }
                state.waiting.append(self)
                return state.waiting.count == 2 ? state.waiting.removeFirst() : nil
            }
            first?.answer(401)
        } else {
            let second = Self.script.withLock { state -> Osub073Twin401Protocol? in
                state.anonymous += 1
                return state.waiting.isEmpty ? nil : state.waiting.removeFirst()
            }
            second?.answer(401)
            answer(200, body: Osub073.rows)
        }
    }

    override func stopLoading() { Self.script.withLock { $0.waiting.removeAll { $0 === self } } }

    private func answer(_ status: Int, body: Data = Data()) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

extension DriveStubSerial {
    @Suite(.serialized) @MainActor struct OpenSubtitlesAppKey073R2Tests {
        @Test func builtInKeyAllowsExplicitSaveAndTruthfulRemoval() throws {
            for refusesDelete in [false, true] {
                let vault = Osub073Vault(key: Osub073.saved, refuseDelete: refusesDelete)
                let client = try Osub073.service(vault)
                let state = OnlineSubtitleState(defaults: nil, isolated: false, makeClient: { client })
                state.refreshKey()
                #expect(state.keyStatus == .init(source: .builtIn, hasSavedKey: true) && state.hasKey)

                let newKey = UUID().uuidString
                state.saveKey(newKey)
                #expect(vault.record.withLock { $0.values[Osub073.keySlot] == newKey })
                #expect(state.message == FL("API Key 已保存到钥匙串"))
                state.saveKey(nil)
                #expect(vault.record.withLock { ($0.values[Osub073.keySlot] != nil) == refusesDelete })
                #expect(state.keyStatus == .init(source: .builtIn, hasSavedKey: refusesDelete) && state.hasKey)
                let message = refusesDelete
                    ? FL("保存失败：\(OpenSubtitlesRESTError.credentialUnavailable.localizedDescription)")
                    : FL("已移除 API Key")
                #expect(state.message == message)
                #expect(vault.record.withLock { $0.reads.isEmpty && $0.writes == [Osub073.keySlot, Osub073.keySlot] })
            }
        }

        @Test func dolbyVisionAttachFailureKeepsCachedFileForTheNextClick() async throws {
            let folder = try ArtworkTestSupport.scratchFolder("osub-cache-engine")
            defer { try? FileManager.default.removeItem(at: folder) }
            let state = OnlineSubtitleState(defaults: nil), hit = Osub073.hit()
            let target = OnlineSubtitleState.Target(url: Osub073.media, generation: 5, cacheGeneration: nil)
            state.announce = { _ in }
            await state.search(for: target, current: { target }, using: { _, _ in [hit] }).value
            let file = folder.appendingPathComponent(OnlineSubtitleState.cacheFileName(target, hit: hit))
            let original = Data("1\n00:00:00,000 --> 00:00:01,000\n1\n".utf8)
            try original.write(to: file)
            let engineError = FlayerError(category: .unsupportedFormat,
                message: FL("杜比视界视频由系统内核播放；外挂字幕需要 mpv 内核，但 mpv 无法还原杜比视界的颜色"),
                recoveries: [.switchEngine(.mpv)])
            var fetches = 0, attached: [URL] = []
            for _ in 0..<2 {
                let job = try #require(state.download(hit, current: { target }, fetch: { _ in fetches += 1; return original },
                    persist: { data, _ in try data.write(to: file); return file }, lookup: { _ in file },
                    attach: { url, _ in attached.append(url); throw engineError }, didAttach: { Issue.record("unexpected attachment success") }))
                await job.value
                #expect((try? Data(contentsOf: file)) == original)
                #expect(state.message == FL("下载失败：\(engineError.localizedDescription)"))
            }
            #expect(attached == [file, file] && fetches == 0)
        }

        @Test func failedLocalSignOutOffersRetryWithoutReusingTheBearer() async throws {
            let vault = Osub073Vault(token: Osub073.token, refuseDelete: true)
            let client = try Osub073.service(vault)
            let login = OnlineSubtitleLoginController(services: .init(
                signIn: { try await client.login(username: $0, password: $1) },
                signOut: { try await client.logout() }, hasToken: { client.hasLoginToken }))
            login.refresh()
            #expect(login.hasToken)
            DriveStubProtocol.install(answers: [.init(), .init(body: Osub073.empty), .init()])

            login.signOut()
            let first = try #require(login.task); await first.value
            #expect(login.hasToken && login.note?.isWarning == true)
            #expect(login.status == FL("退出登录失败：\(OpenSubtitlesRESTError.credentialUnavailable.localizedDescription)"))
            #expect(vault.record.withLock { $0.values[Osub073.tokenSlot] != nil })
            _ = try await client.search(mediaURL: Osub073.media)
            let anonymous = DriveStubProtocol.requests.last?.value(forHTTPHeaderField: "Authorization") == nil
            #expect(anonymous)

            vault.record.withLock { $0.refuseDelete = false }
            login.signOut()
            let retry = try #require(login.task); await retry.value
            #expect(!login.hasToken && !client.hasLoginToken)
            #expect(vault.record.withLock { $0.values[Osub073.tokenSlot] == nil })
            #expect(DriveStubProtocol.requests.map(\.httpMethod) == ["DELETE", "GET", "DELETE"])
        }

        @Test func newSignInClearsFailedLogoutAndExpiryStillHidesTheRetryButton() async throws {
            let vault = Osub073Vault(token: Osub073.token, refuseDelete: true)
            let client = try Osub073.service(vault)
            let replacement = Osub073.token
            let reply = try Osub073.json(["token": replacement])
            DriveStubProtocol.install(answers: [.init(), .init(body: reply), .init(status: 401), .init(body: Osub073.empty)])
            await #expect(throws: OpenSubtitlesRESTError.credentialUnavailable) { try await client.logout() }
            #expect(client.hasLoginToken)
            _ = try await client.login(username: "fixture", password: Osub073.token)
            #expect(vault.record.withLock { $0.values[Osub073.tokenSlot] == replacement })

            var notices = 0
            let result = try await client.searchDetails(mediaURL: Osub073.media, languages: [], onExpiry: { notices += 1 })
            #expect(result.signInExpired && notices == 1 && !client.hasLoginToken)
            #expect(vault.record.withLock { $0.values[Osub073.tokenSlot] == replacement })
            let requests = DriveStubProtocol.requests
            try #require(requests.count == 4)
            let usedOnlyBeforeExpiry = requests[2].value(forHTTPHeaderField: "Authorization") == "Bearer " + replacement
                && requests[3].value(forHTTPHeaderField: "Authorization") == nil
            #expect(usedOnlyBeforeExpiry)
        }

        @Test func bothRequestsForTheSameExpiredBearerReceiveTheirOwnNotification() async throws {
            let vault = Osub073Vault(token: Osub073.token, refuseDelete: true)
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [Osub073Twin401Protocol.self]
            let transport = URLSession(configuration: config)
            defer { transport.finishTasksAndInvalidate() }
            let keys = try Osub073.keys(["format": 1, "opensubtitles": Osub073.built])
            let client = try OpenSubtitlesRESTClient(credentials: vault, session: transport, keys: keys)
            Osub073Twin401Protocol.script.withLock { $0 = .init() }
            defer { Osub073Twin401Protocol.script.withLock { $0 = .init() } }

            var notices = [Int]()
            let one = Task { try await client.searchDetails(mediaURL: Osub073.media, languages: [], onExpiry: { notices.append(1) }) }
            let two = Task { try await client.searchDetails(mediaURL: Osub073.media, languages: [], onExpiry: { notices.append(2) }) }
            let first = try await one.value, second = try await two.value
            #expect(first.signInExpired && second.signInExpired && notices.sorted() == [1, 2])
            #expect(first.hits.map(\.id) == ["42"] && second.hits.map(\.id) == ["42"])
            #expect(!client.hasLoginToken)
            #expect(vault.record.withLock { $0.writes == [Osub073.tokenSlot] })
            #expect(Osub073Twin401Protocol.script.withLock { $0.authorized == 2 && $0.anonymous == 2 && $0.waiting.isEmpty })
        }

        @Test func staleDownloadAfterReplacementCannotReportTheNewSessionExpired() async throws {
            let backend = Osub073RecordingBackend()
            let vault = TranslationCredentialStore(service: "org.flayer.tests." + UUID().uuidString, backend: backend)
            let keys = try Osub073.keys(["format": 1, "opensubtitles": Osub073.built])
            let client = try OpenSubtitlesRESTClient(credentials: vault, session: .init(configuration: DriveStubProtocol.configuration), keys: keys)
            try client.saveLoginToken(Osub073.token)
            let replacement = Osub073.token
            DriveStubProtocol.install { _ in
                do { try OpenSubtitlesRESTClient(credentials: vault, keys: keys).saveLoginToken(replacement) }
                catch { Issue.record("fixture could not replace its bearer") }
                return .init(status: 401)
            }
            var notices = 0
            await #expect(throws: OpenSubtitlesRESTError.applicationRejected) {
                try await client.downloadDetails(Osub073.hit(), onExpiry: { notices += 1 })
            }
            #expect(notices == 0 && client.hasLoginToken && DriveStubProtocol.requests.count == 1)
            let retained = try vault.token(for: Osub073.tokenSlot) == replacement
            #expect(retained)
        }

    }
}
