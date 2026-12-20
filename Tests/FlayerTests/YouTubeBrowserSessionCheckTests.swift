import Foundation
import Testing
@testable import Flayer

@Suite("YouTube browser session check")
struct YouTubeBrowserSessionCheckTests {
    private actor Runner: LiveToolRunning {
        struct Call: Equatable {
            let executable: URL
            let arguments: [String]
        }

        let result: Result<LiveToolOutput, LiveResolverError>
        private(set) var calls: [Call] = []

        init(_ result: Result<LiveToolOutput, LiveResolverError>) {
            self.result = result
        }

        func run(executable: URL, arguments: [String], timeout: TimeInterval, privateDirectory: URL?) async throws -> LiveToolOutput {
            calls.append(.init(executable: executable, arguments: arguments))
            return try result.get()
        }
    }

    private let executable = URL(fileURLWithPath: "/fixture/yt-dlp")
    private let marker = YouTubeBrowserSessionCheck.successMarker

    @Test func classifiesResolverWordingWithoutConfusingExtractionAndSignIn() {
        let cases: [(YtDlpBrowser, Int32, String, String, YouTubeBrowserSessionOutcome)] = [
            (.chrome, 0, marker, "", .signedIn),
            (.chrome, 1, marker, "", .inconclusive),
            (.chrome, 0, "Extracted 321 cookies from chrome", "", .inconclusive),
            (.chrome, 1, "", "ERROR: [youtube:subscriptions] :ytsubs: Login details are needed to download this content. Use --cookies-from-browser or --cookies for the authentication", .signedOut),
            (.chrome, 0, marker, "WARNING: [youtube:tab] The provided YouTube account cookies are no longer valid.", .signedOut),
            (.chrome, 1, "", "ERROR: [youtube:tab] Sign in to confirm you’re not a bot. Use --cookies-from-browser or --cookies for the authentication", .inconclusive),
            (.chrome, 0, marker, "WARNING: find-generic-password failed\nWARNING: cannot decrypt v10 cookies: no key found", .cookieStoreUnreadable(.keychainAccess)),
            (.chrome, 1, "", "WARNING: exception running find-generic-password: operation failed", .cookieStoreUnreadable(.keychainAccess)),
            (.brave, 1, "", "WARNING: failed to decrypt cookie (AES-CBC) because UTF-8 decoding failed. Possibly the key is wrong?", .cookieStoreUnreadable(.decryptionFailed)),
            (.edge, 0, "Extracted 0 cookies from edge (14 could not be decrypted)", "", .cookieStoreUnreadable(.decryptionFailed)),
            (.chrome, 1, "", "WARNING: Keychain lookup finished\nERROR: request failed with HTTP 200 body", .inconclusive),
            (.chrome, 1, "", "ERROR: could not find chrome cookies database in \"/fixture/profile\"", .cookieStoreUnreadable(.profileMissing)),
            (.firefox, 1, "", "ERROR: Could not find Firefox profile: no such file", .cookieStoreUnreadable(.profileMissing)),
            (.safari, 1, "", "ERROR: [Errno 1] Operation not permitted: '/fixture/Cookies.binarycookies'", .cookieStoreUnreadable(.safariFullDiskAccess)),
            (.safari, 1, "", "ERROR: could not find safari cookies database", .cookieStoreUnreadable(.safariStoreMissing)),
            (.opera, 1, "", "ERROR: The selected browser is not installed", .cookieStoreUnreadable(.browserNotInstalled)),
            (.firefox, 1, "", "ERROR: Failed to load cookies", .cookieStoreUnreadable(.unknown)),
            (.chrome, 2, "", "yt-dlp: error: no such option: --cookies-from-browser", .resolverUnavailable),
            (.chrome, 1, "", "ERROR: No suitable extractor found for URL :ytsubs", .resolverUnavailable),
            (.chrome, 1, "", "ERROR: [youtube:tab] Unable to download webpage: HTTP Error 503: Service Unavailable", .networkFailure),
            (.chrome, 1, "", "ERROR: [youtube:tab] Unable to download webpage: The read operation timed out", .timedOut)
        ]
        for (index, fixture) in cases.enumerated() {
            let (browser, code, stdout, stderr, expected) = fixture
            let outcome = YouTubeBrowserSessionCheck.classify(exitCode: code, stdout: Data(stdout.utf8), stderr: Data(stderr.utf8), browser: browser)
            #expect(outcome == expected, "classifier fixture \(index)")
        }
    }

    @Test func requiresBothSwitchAndConfirmationAndPassesOnlyTheEffectiveBrowserName() async throws {
        let runner = Runner(.success(.init(stdout: Data(marker.utf8), exitCode: 0)))
        let check = YouTubeBrowserSessionCheck(executable: executable, runner: runner)
        let current = GoogleBrowserLoginSetting.currentNoticeVersion
        for (enabled, notice) in [(false, 0), (false, current), (true, 0)] {
            let setting = GoogleBrowserLoginSetting(enabled: enabled, confirmedNoticeVersion: notice, chosen: .chrome)
            await #expect(throws: YouTubeBrowserSessionCheck.Refusal.optInRequired) {
                try await check.check(setting: setting, defaultBrowser: .safari)
            }
        }
        var setting = GoogleBrowserLoginSetting(enabled: true, confirmedNoticeVersion: current)
        await #expect(throws: YouTubeBrowserSessionCheck.Refusal.browserUnavailable) {
            try await check.check(setting: setting, defaultBrowser: nil)
        }
        #expect(await runner.calls.isEmpty)

        let explicit = GoogleBrowserLoginSetting(enabled: true, confirmedNoticeVersion: current, chosen: .chrome)
        #expect(try await check.check(setting: explicit, defaultBrowser: .safari) == .signedIn)
        setting.chosen = nil
        #expect(try await check.check(setting: setting, defaultBrowser: .firefox) == .signedIn)
        let calls = await runner.calls
        #expect(calls.map(\.executable) == [executable, executable])
        #expect(calls.map { Array($0.arguments.suffix(3)) } ==
                [["--cookies-from-browser", "chrome", ":ytsubs"], ["--cookies-from-browser", "firefox", ":ytsubs"]])
        for call in calls {
            #expect(call.arguments.contains("--simulate"))
            #expect(call.arguments.contains("1:0"))
            #expect(call.arguments.contains("playlist:\(marker)"))
            #expect(!call.arguments.contains("--flat-playlist"))
            #expect(!call.arguments.contains("--cookies") && !call.arguments.contains("--no-warnings"))
        }
    }

    @Test func disambiguatesAMissingBrowserAndHandlesMissingOrTimedOutResolver() async throws {
        let setting = GoogleBrowserLoginSetting(enabled: true, confirmedNoticeVersion: GoogleBrowserLoginSetting.currentNoticeVersion, chosen: .chrome)
        let runner = Runner(.success(.init(stdout: Data(), exitCode: 1, stderr: Data("ERROR: could not find chrome cookies database in /fixture/profile".utf8))))
        let missing = YouTubeBrowserSessionCheck(executable: executable, runner: runner, isBrowserInstalled: { $0 != .chrome })
        #expect(try await missing.check(setting: setting, defaultBrowser: nil) == .cookieStoreUnreadable(.browserNotInstalled))
        let noExecutable = YouTubeBrowserSessionCheck(executable: nil, runner: runner)
        #expect(try await noExecutable.check(setting: setting, defaultBrowser: nil) == .resolverUnavailable)
        #expect(await runner.calls.count == 1)
        let timeoutRunner = Runner(.failure(.timedOut))
        let timeout = YouTubeBrowserSessionCheck(executable: executable, runner: timeoutRunner)
        #expect(try await timeout.check(setting: setting, defaultBrowser: nil) == .timedOut)
        #expect(await timeoutRunner.calls.count == 1)
    }

    @MainActor
    @Test func storesOnlyTheClassifiedOutcomeAndTimestampFromUntrustedOutput() async {
        let fakeIdentity = "fixture-person@example.invalid"
        let fakeValue = "fixture-sensitive-text"
        let runner = Runner(.success(.init(stdout: Data(fakeIdentity.utf8), exitCode: 1,
                                          stderr: Data("WARNING: find-generic-password failed for \(fakeValue)".utf8))))
        let check = YouTubeBrowserSessionCheck(executable: executable, runner: runner)
        let date = Date(timeIntervalSince1970: 42)
        let model = YouTubeBrowserAccountModel(checker: check, now: { date })
        let setting = GoogleBrowserLoginSetting(enabled: true, confirmedNoticeVersion: GoogleBrowserLoginSetting.currentNoticeVersion, chosen: .chrome)
        model.update(setting: setting, defaultBrowser: nil)
        await model.check()
        #expect(model.state == .checked(.init(outcome: .cookieStoreUnreadable(.keychainAccess), checkedAt: date)))
        let userVisible = model.state.statusText + (model.state.detailText ?? "") + String(reflecting: model.state)
        #expect(!userVisible.contains(fakeIdentity) && !userVisible.contains(fakeValue))
    }

    @Test func everyUserVisibleMessageIsFreeOfPathsAndAddresses() {
        let failures: [BrowserCookieReadFailure] = [.keychainAccess, .decryptionFailed, .profileMissing, .safariFullDiskAccess, .safariStoreMissing, .browserNotInstalled, .unknown]
        let outcomes: [YouTubeBrowserSessionOutcome] = [.signedIn, .signedOut, .resolverUnavailable, .networkFailure, .timedOut, .inconclusive]
            + failures.map { .cookieStoreUnreadable($0) }
        let texts = failures.map(\.message) + outcomes.map(\.statusText) + outcomes.compactMap(\.message)
        for text in texts { #expect(!text.contains("/") && !text.contains("@") && !text.contains("\\"), "\(text)") }
    }
}
