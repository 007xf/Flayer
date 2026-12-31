import Foundation
import Testing
@testable import Flayer

/// A scripted helper: the n-th run answers with the n-th output; every run's arguments and cookie file are recorded.
private actor ScriptedHelper: LiveToolRunning {
    struct Run: Sendable { let arguments: [String]; let urlLine: String; let cookieFile: String? }
    private var outputs: [LiveToolOutput]
    private(set) var runs: [Run] = []
    init(_ outputs: [LiveToolOutput]) { self.outputs = outputs }
    func run(executable: URL, arguments: [String], timeout: TimeInterval, privateDirectory: URL?) async throws -> LiveToolOutput {
        let list = arguments.firstIndex(of: "--batch-file").map { arguments[$0 + 1] }
        let urlLine = list.flatMap { try? String(contentsOfFile: $0, encoding: .utf8) }?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let jar = arguments.firstIndex(of: "--cookies").map { arguments[$0 + 1] }
        runs.append(Run(arguments: arguments, urlLine: urlLine, cookieFile: jar.flatMap { try? String(contentsOfFile: $0, encoding: .utf8) }))
        return outputs.isEmpty ? LiveToolOutput(stdout: Data(), exitCode: 1) : outputs.removeFirst()
    }
}

private actor FakeCookies: LiveCookieProviding {
    var stored: [HTTPCookie]
    let visitor: [HTTPCookie]
    private(set) var storedCalls = 0, visitorCalls = 0
    init(stored: [HTTPCookie] = [], visitor: [HTTPCookie] = []) { self.stored = stored; self.visitor = visitor }
    func storedCookies(platformID: String) async -> [HTTPCookie] { storedCalls += 1; return stored }
    func anonymousCookies(platformID: String) async -> [HTTPCookie] { visitorCalls += 1; return visitor }
}

private func cookie(_ name: String, _ value: String, domain: String = ".bilibili.com") -> HTTPCookie {
    HTTPCookie(properties: [.domain: domain, .path: "/", .name: name, .value: value, .secure: "TRUE"])!
}

private let ytDLP = LiveToolCapabilities(ytDLP: URL(fileURLWithPath: "/fixture/bin/yt-dlp"))

private func success(height: Int = 480) throws -> LiveToolOutput {
    let formats: [[String: Any]] = [["format_id": "f\(height)", "url": "https://cdn.example.com/v\(height).mp4", "vcodec": "avc1.64001F", "acodec": "mp4a.40.2",
                                     "protocol": "https", "height": height, "width": height * 16 / 9, "tbr": 900]]
    return LiveToolOutput(stdout: try JSONSerialization.data(withJSONObject: ["id": "fixture", "title": "Fixture video", "is_live": false, "formats": formats]), exitCode: 0)
}
private func failure(_ kind: LiveToolFailureKind?) -> LiveToolOutput { LiveToolOutput(stdout: Data(), exitCode: 1, failureKind: kind) }

private func room(_ page: String) -> LiveRoomInfo {
    LiveRoomInfo(platform: .init(id: "generic", displayName: URL(string: page)?.host ?? "", brandColorHex: 0), roomID: "", pageURL: URL(string: page)!, title: "")
}

@Suite("Link failures and visitor cookies")
struct LinkFailureAndCookieTests {
    // MARK: Messages

    @Test func theMessageSaysWhatTheThingIs() {
        let video = LinkContext(url: URL(string: "https://www.bilibili.com/video/BV1Ab4y1c7De")!)
        let live = LinkContext(url: URL(string: "https://live.bilibili.com/1234567")!)
        let page = LinkContext(url: URL(string: "https://example.com/some/page")!)
        #expect(video.subject == .video && live.subject == .liveRoom && page.subject == .page && !page.isKnownPlatform)
        for kind in [LiveToolFailureKind?.none, .loginRequired, .needsSiteCookies, .regionBlocked, .membershipRequired, .videoUnavailable, .offline, .unsupportedSite, .drmProtected] {
            let message = LinkFailure.error(kind, context: video).message
            #expect(!message.contains("直播"), "A video page is never described as a live room: \(message)")
            #expect(!message.contains("房间") && !message.contains("未开播"), "\(message)")
        }
        #expect(LinkFailure.error(.offline, context: live).message.contains("未开播"), "A live room that is offline says offline")
        #expect(LinkFailure.error(nil, context: video).message.contains("视频") && LinkFailure.error(nil, context: video).message.contains("哔哩哔哩"))
        // Login: names the platform and has the login category the action hook keys on.
        let login = LinkFailure.error(.loginRequired, context: video)
        #expect(login.category == .liveLoginRequired && login.message.contains("哔哩哔哩") && login.message.contains("登录"))
        // Region and membership limits are named.
        #expect(LinkFailure.error(.regionBlocked, context: video).message.contains("地区"))
        #expect(LinkFailure.error(.membershipRequired, context: video).message.contains("会员"))
        #expect(LinkFailure.error(.membershipRequired, context: live).message.contains("会员"))
        // An unsupported site says that the site is not supported.
        let unsupported = LinkFailure.error(.unsupportedSite, context: page).message
        #expect(unsupported.contains("不支持") && unsupported.contains("example.com"))
        #expect(LinkFailure.error(.unsupportedSite, context: LinkContext(url: URL(string: "https://www.kuaishou.com/short-video/3xfixture")!)).message.contains("快手"))
        // No context keeps the wording callers always had.
        #expect(LiveToolFailureKind.loginRequired.error.message == FL("平台需要登录或访问权限，请先在“设置 › 账号”中登录后重试"))
    }

    @Test func theMessagesReadAsEnglishWhenAsked() {
        FlayerL10n.$override.withValue(.en) {
            let video = LinkContext(url: URL(string: "https://www.bilibili.com/video/BV1Ab4y1c7De")!)
            let message = LinkFailure.error(.loginRequired, context: video).message
            #expect(message.contains("Bilibili") && message.contains("video") && !FlayerLocalizationTests.hasCJK(message), "\(message)")
            #expect(!FlayerLocalizationTests.hasCJK(LinkFailure.error(.membershipRequired, context: video).message))
            #expect(!FlayerLocalizationTests.hasCJK(LiveResolverError.noAddress.localizedDescription))
        }
    }

    @Test func theHelpersOutputIsClassified() {
        func kind(_ text: String) -> LiveToolFailureKind? { LiveToolFailureKind.classify(Data(text.utf8)) }
        #expect(kind("ERROR: [BiliBili] BV1Ab4y1c7De: Unable to download JSON metadata: HTTP Error 412: Precondition Failed") == .needsSiteCookies)
        #expect(kind("ERROR: [Douyin] 7300000000000000001: Fresh cookies (not necessarily logged in) are needed") == .needsSiteCookies)
        #expect(kind("ERROR: [youtube] x: Sign in to confirm you’re not a bot") == .loginRequired)
        #expect(kind("ERROR: [BiliBili] x: This video is only available for Bilibili VIP members") == .membershipRequired)
        #expect(kind("ERROR: [youtube] x: Join this channel to get access to members-only content") == .membershipRequired)
        #expect(kind("ERROR: [youtube] x: Video unavailable. This video has been removed by the uploader") == .videoUnavailable)
        #expect(kind("ERROR: [BiliBili] x: Unable to download JSON metadata: HTTP Error 404: Not Found") == .videoUnavailable)
        #expect(kind("ERROR: Unsupported URL: https://www.kuaishou.com/short-video/3xfixture") == .unsupportedSite)
        #expect(kind("ERROR: The video is not available in your country") == .regionBlocked)
    }

    // MARK: The Google option cannot read the browser's cookies

    @Test func theHelpersCookieReadingFailuresAreRecognisedFromInventedOutput() {
        func kind(_ text: String) -> LiveToolFailureKind? { LiveToolFailureKind.classify(Data(text.utf8)) }
        let unreadable = [
            "ERROR: could not find chrome cookies database in /invented/profile/dir",
            "ERROR: Failed to decrypt with the keychain password: invented",
            "ERROR: [Errno 1] Operation not permitted: '/invented/Cookies.binarycookies'",
            "ERROR: unable to read cookies: Operation not permitted",
            "ERROR: could not find firefox profile: not found; cookie store unavailable",
            "ERROR: Could not decrypt cookie values"
        ]
        for text in unreadable { #expect(kind(text) == .browserCookiesUnreadable, "\(text)") }
        // A sign-in refusal that only suggests the option is still a sign-in refusal.
        #expect(kind("ERROR: [youtube] x: Sign in to confirm you’re not a bot. Use --cookies-from-browser or --cookies for the authentication") == .loginRequired)
        #expect(kind("ERROR: [BiliBili] x: Unable to download JSON metadata: HTTP Error 412: Precondition Failed") == .needsSiteCookies)
    }

    @Test func aFailureToReadTheBrowsersCookiesGetsItsOwnMessageAndAWayToTheSettings() async throws {
        var options = LiveRankingOptions()
        options.googleCookieBrowser = .chrome
        let page = "https://www.youtube.com/watch?v=abc"
        let helper = ScriptedHelper([failure(.browserCookiesUnreadable)])
        do {
            _ = try await NativeLiveResolver.helperResolution(room: room(page), capabilities: ytDLP, runner: helper, options: options)
            Issue.record("must fail")
        } catch let error as NativeLiveError {
            #expect(error.message.contains("Cookie") && error.message.contains("钥匙串") && error.message.contains("完全磁盘访问") && error.message.contains("账号"), "\(error.message)")
            #expect(!error.message.contains("没有返回可播放"), "not the generic message")
            let flayer = error.flayerError
            #expect(flayer.recoveries == [.retry], "Accounts is named in the message and the Live settings button is gone")
            #expect(!flayer.message.contains("/") && flayer.detail == nil, "no raw helper text")
        }
        // The message belongs to the option: without it, the same helper answer is the generic failure.
        let plain = ScriptedHelper([failure(.browserCookiesUnreadable)])
        do {
            _ = try await NativeLiveResolver.helperResolution(room: room(page), capabilities: ytDLP, runner: plain)
            Issue.record("must fail")
        } catch let error as NativeLiveError {
            #expect(!error.message.contains("钥匙串"), "\(error.message)")
        }
    }

    @Test func theCookieReadingMessageIsEnglishWhenAsked() {
        FlayerL10n.$override.withValue(.en) {
            let message = LinkFailure.error(.browserCookiesUnreadable, context: LinkContext(url: URL(string: "https://www.youtube.com/watch?v=abc")!)).message
            #expect(!FlayerLocalizationTests.hasCJK(message) && message.contains("Keychain") && message.contains("Full Disk Access") && message.contains("Accounts"), "\(message)")
        }
    }

    @Test func aCookieWarningOnSuccessfulResolutionKeepsTheStreamsAndAddsOneWarning() async throws {
        let playable = try success()
        let warning = Data("WARNING: cannot decrypt v10 cookies: no key found\n".utf8)
        let helper = ScriptedHelper([.init(stdout: playable.stdout, exitCode: 0, stderr: warning)])
        let resolver = NativeLiveResolver(session: .init(store: .init()), capabilities: ytDLP, runner: helper)
        let page = URL(string: "https://www.youtube.com/watch?v=fixture0001")!
        let result = try await resolver.resolve(url: page, probe: false, options: .init(googleCookieBrowser: .chrome))
        #expect(result.selected.height == 480)
        #expect(result.browserCookieReadFailure == .keychainAccess)
        #expect(result.warnings.filter { $0 == BrowserCookieReadFailure.keychainAccess.message }.count == 1)
        let runs = await helper.runs
        #expect(runs.count == 1)
        let run = try #require(runs.first)
        #expect(run.arguments.contains("--cookies-from-browser") && !run.arguments.contains("--no-warnings"))
    }

    @Test func anUnreadableBrowserStoreFallsBackToOneAnonymousYouTubeExtraction() async throws {
        let unreadable = Data("ERROR: could not find chrome cookies database in /invented/profile/dir\n".utf8)
        let helper = ScriptedHelper([.init(stdout: Data(), exitCode: 1, stderr: unreadable), try success()])
        let page = "https://www.youtube.com/@fixture/live"
        let liveRoom = LiveRoomInfo(platform: .init(id: "youtube", displayName: "YouTube", brandColorHex: 0),
                                    roomID: "fixture", pageURL: URL(string: page)!, title: "")
        let tools = LiveToolCapabilities(streamlink: URL(fileURLWithPath: "/fixture/streamlink"), ytDLP: ytDLP.ytDLP)
        let session = LiveHTTPSession(store: LiveSessionStore())
        await session.store.importCookies([cookie("LOGIN_INFO", "FIXTURE-OWN-YT", domain: ".youtube.com")], platformID: "youtube")
        let result = try await NativeLiveResolver.helperResolution(room: liveRoom, session: session, capabilities: tools,
                                                                   runner: helper, options: .init(googleCookieBrowser: .chrome))
        #expect(result.provider == .ytDLP && result.candidates.first?.height == 480)
        #expect(result.browserCookieReadFailure == .profileMissing)
        let runs = await helper.runs
        #expect(runs.count == 2)
        let browserRun = try #require(runs.first)
        let anonymousRun = try #require(runs.dropFirst().first)
        #expect(browserRun.arguments.contains("--cookies-from-browser") && browserRun.arguments.contains("chrome"))
        #expect(!anonymousRun.arguments.contains("--cookies-from-browser"))
        // The browser run carries none of Flayer's own cookies; the retry without the browser route keeps using them.
        #expect(runs.allSatisfy { $0.urlLine == page })
        #expect(browserRun.cookieFile == nil)
        #expect(anonymousRun.cookieFile?.contains("FIXTURE-OWN-YT") == true)
    }

    @Test func aCookieFailureDoesNotMaskTheAnonymousRetrysOwnFailure() async throws {
        let unreadable = Data("ERROR: could not find chrome cookies database in /invented/profile/dir\n".utf8)
        let page = "https://www.youtube.com/watch?v=fixture0001"
        let cases: [(LiveToolFailureKind?, FlayerError.Category?)] = [
            (.videoUnavailable, nil), (.regionBlocked, .liveRegionBlocked), (.drmProtected, .drmProtected), (.offline, nil)
        ]
        for (kind, category) in cases {
            let helper = ScriptedHelper([.init(stdout: Data(), exitCode: 1, failureKind: .browserCookiesUnreadable, stderr: unreadable), failure(kind)])
            do {
                _ = try await NativeLiveResolver.helperResolution(room: room(page), capabilities: ytDLP, runner: helper, options: .init(googleCookieBrowser: .chrome))
                Issue.record("must fail")
            } catch let error as NativeLiveError {
                #expect(error.message != BrowserCookieReadFailure.profileMissing.message, "\(String(describing: kind)): \(error.message)")
                if let category { #expect(error.category == category) }
                #expect(error.browserCookieReadFailure == .profileMissing, "the coordinator can still announce it")
            }
        }
        // A missing sign-in is the one failure the unreadable store can explain.
        for kind in [LiveToolFailureKind?.none, .loginRequired, .membershipRequired] {
            let helper = ScriptedHelper([.init(stdout: Data(), exitCode: 1, failureKind: .browserCookiesUnreadable, stderr: unreadable), failure(kind)])
            do {
                _ = try await NativeLiveResolver.helperResolution(room: room(page), capabilities: ytDLP, runner: helper, options: .init(googleCookieBrowser: .chrome))
                Issue.record("must fail")
            } catch let error as NativeLiveError {
                #expect(error.message == BrowserCookieReadFailure.profileMissing.message, "\(String(describing: kind))")
            }
        }
    }

    @Test func aRankingFailureKeepsItsOwnMeaningAndCarriesTheCookieFailure() async throws {
        let playable = try success()
        let warning = Data("WARNING: cannot decrypt v10 cookies: no key found\n".utf8)
        let helper = ScriptedHelper([.init(stdout: playable.stdout, exitCode: 0, stderr: warning)])
        let resolver = NativeLiveResolver(session: .init(store: .init()), capabilities: ytDLP, runner: helper)
        let page = URL(string: "https://www.youtube.com/watch?v=fixture0001")!
        do {
            _ = try await resolver.resolve(url: page, policy: .maximumHeight(100), probe: false, options: .init(googleCookieBrowser: .chrome))
            Issue.record("the 480p stream is above the cap")
        } catch let error as NativeLiveError {
            #expect(error.message != BrowserCookieReadFailure.keychainAccess.message)
            #expect(error.browserCookieReadFailure == .keychainAccess)
        }
    }

    @Test func theBrowserRouteAsksYtDlpFirstOnAYouTubeLivePageAndStreamlinkFirstWithoutIt() async throws {
        let tools = LiveToolCapabilities(streamlink: URL(fileURLWithPath: "/fixture/streamlink"), ytDLP: URL(fileURLWithPath: "/fixture/yt-dlp"))
        let page = "https://www.youtube.com/@fixture/live"
        let liveRoom = LiveRoomInfo(platform: .init(id: "youtube", displayName: "YouTube", brandColorHex: 0), roomID: "fixture", pageURL: URL(string: page)!, title: "")
        func firstTool(_ browser: YtDlpBrowser?) async -> String? {
            let helper = ScriptedHelper([])
            _ = try? await NativeLiveResolver.helperResolution(room: liveRoom, capabilities: tools, runner: helper, options: .init(googleCookieBrowser: browser))
            return await helper.runs.first.map { $0.arguments.contains("--ignore-config") ? "yt-dlp" : "streamlink" }
        }
        #expect(await firstTool(.chrome) == "yt-dlp")
        #expect(await firstTool(nil) == "streamlink")
    }

    @Test func theDefaultYtDlpInvocationStillSilencesWarningsAndTheBrowserRouteDoesNot() {
        let file = URL(fileURLWithPath: "/fixture/request.txt")
        #expect(LiveResolver.arguments(for: .ytDLP, requestFile: file).contains("--no-warnings"))
        #expect(!LiveResolver.arguments(for: .ytDLP, requestFile: file, includeWarnings: true).contains("--no-warnings"))
    }

    @Test func theProcessRunnerKeepsStderrOnlyForTheBrowserRoute() async throws {
        let sh = URL(fileURLWithPath: "/bin/sh")
        let withRoute = try await LiveProcessRunner().run(executable: sh, arguments: ["-c", "echo FIXTURE-DIAGNOSTIC >&2", "--cookies-from-browser", "chrome"], timeout: 10)
        #expect(String(decoding: withRoute.stderr, as: UTF8.self).contains("FIXTURE-DIAGNOSTIC"))
        let without = try await LiveProcessRunner().run(executable: sh, arguments: ["-c", "echo FIXTURE-DIAGNOSTIC >&2"], timeout: 10)
        #expect(without.stderr.isEmpty)
    }

    @MainActor @Test func playbackEmitsOneCookieWarningPerOpenAcrossRefreshes() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MediaLibrary(databaseURL: directory.appendingPathComponent("library.sqlite"))
        let playlist = PlaylistStore(fileURL: directory.appendingPathComponent("playlist.json"), persistHistory: false)
        let coordinator = PlaybackCoordinator(configuration: .init(audioEnabled: false, persistHistory: false),
                                               playlist: playlist, library: library, commandDefaults: TemporaryDefaults.make())
        defer { library.close() }
        let first = coordinator.generation
        let warning = BrowserCookieReadFailure.keychainAccess
        coordinator.announceBrowserCookieReadFailure(warning, token: first)
        coordinator.announceBrowserCookieReadFailure(warning, token: first)
        coordinator.announceBrowserCookieReadFailure(.profileMissing, token: first)
        coordinator.close()
        coordinator.announceBrowserCookieReadFailure(.unknown, token: first)
        coordinator.announceBrowserCookieReadFailure(warning, token: coordinator.generation)
        let end = "fixture end"
        coordinator.announceMessage(end, symbol: nil)

        var notices: [FlayerEvent] = []
        for await event in coordinator.events {
            if event == .message(end, symbol: nil) { break }
            if case .message = event { notices.append(event) }
        }
        #expect(notices == Array(repeating: .message(warning.message, symbol: "exclamationmark.triangle"), count: 2))
    }

    // MARK: Visitor cookies (B4)

    @Test func aBilibiliVideoThatTheSiteRefusesAnonymouslyIsResolvedWithVisitorCookiesFromFlayersOwnStore() async throws {
        let visitor = cookie("buvid3", "FIXTURE-VISITOR-0001")
        let helper = ScriptedHelper([failure(.needsSiteCookies), try success()])
        let cookies = FakeCookies(visitor: [visitor])
        let result = try await NativeLiveResolver.helperResolution(room: room("https://www.bilibili.com/video/BV1Ab4y1c7De?p=2"), capabilities: ytDLP,
                                                                   runner: helper, cookieProvider: cookies)
        let runs = await helper.runs
        #expect(runs.count == 2)
        #expect(runs[0].cookieFile == nil, "The first try is anonymous")
        let jar = try #require(runs[1].cookieFile)
        #expect(jar.contains("buvid3\tFIXTURE-VISITOR-0001"), "The second try carries the visitor cookies of Flayer's own store")
        #expect(runs.allSatisfy { run in !run.arguments.joined(separator: " ").contains("FIXTURE-VISITOR") }, "A cookie never appears in the arguments")
        #expect(await cookies.visitorCalls == 1)
        #expect(result.anonymousPlatformID == "bilibili", "The answer came without a login")
        #expect(result.candidates.first?.height == 480)
    }

    @Test func aLoginMadeInFlayersBrowserIsUsedAndNoVisitIsMade() async throws {
        let login = cookie("SESSDATA", "FIXTURE-LOGIN-0002")
        let helper = ScriptedHelper([try success(height: 1080)])
        let cookies = FakeCookies(stored: [login], visitor: [cookie("buvid3", "FIXTURE-VISITOR-0001")])
        let result = try await NativeLiveResolver.helperResolution(room: room("https://www.bilibili.com/video/BV1Ab4y1c7De"), capabilities: ytDLP,
                                                                   runner: helper, cookieProvider: cookies)
        let runs = await helper.runs
        #expect(runs.count == 1 && runs[0].cookieFile?.contains("SESSDATA\tFIXTURE-LOGIN-0002") == true)
        #expect(await cookies.visitorCalls == 0)
        #expect(result.anonymousPlatformID == nil)
    }

    @Test func theSessionStoreComesBeforeAnyVisit() async throws {
        let session = LiveHTTPSession(store: LiveSessionStore())
        await session.store.importCookies([cookie("SESSDATA", "FIXTURE-LOGIN-0003")], platformID: "bilibili")
        let helper = ScriptedHelper([try success()])
        let cookies = FakeCookies()
        _ = try await NativeLiveResolver.helperResolution(room: room("https://www.bilibili.com/video/BV1Ab4y1c7De"), session: session, capabilities: ytDLP,
                                                          runner: helper, cookieProvider: cookies)
        let storedCalls = await cookies.storedCalls, first = await helper.runs[0]
        #expect(storedCalls == 0 && first.cookieFile?.contains("FIXTURE-LOGIN-0003") == true)
    }

    @Test func aRefusalAfterTheVisitGetsOneMoreTryAndThenSucceeds() async throws {
        let helper = ScriptedHelper([failure(.needsSiteCookies), failure(.needsSiteCookies), try success()])
        let cookies = FakeCookies(visitor: [cookie("buvid3", "FIXTURE-VISITOR-0001")])
        let result = try await NativeLiveResolver.helperResolution(room: room("https://www.bilibili.com/video/BV1Ab4y1c7De"), capabilities: ytDLP,
                                                                   runner: helper, cookieProvider: cookies, retryPause: 0)
        let runs = await helper.runs, visits = await cookies.visitorCalls
        #expect(runs.count == 3 && visits == 1, "Three helper runs, one visit")
        #expect(runs[0].cookieFile == nil && runs[1].cookieFile?.contains("FIXTURE-VISITOR-0001") == true && runs[2].cookieFile?.contains("FIXTURE-VISITOR-0001") == true)
        #expect(result.candidates.first?.height == 480)
    }

    @Test func aSiteThatStillRefusesGetsOneVisitAndAnHonestMessage() async throws {
        let helper = ScriptedHelper([failure(.needsSiteCookies), failure(.needsSiteCookies), failure(.needsSiteCookies)])
        let cookies = FakeCookies(visitor: [cookie("buvid3", "FIXTURE-VISITOR-0001")])
        do {
            _ = try await NativeLiveResolver.helperResolution(room: room("https://www.bilibili.com/video/BV1Ab4y1c7De"), capabilities: ytDLP,
                                                              runner: helper, cookieProvider: cookies, retryPause: 0)
            Issue.record("must fail")
        } catch let error as NativeLiveError {
            #expect(error.category == .liveLoginRequired && error.message.contains("哔哩哔哩") && error.message.contains("视频") && !error.message.contains("直播"))
            #expect(LinkFailure.loginRecoveries(page: URL(string: "https://www.bilibili.com/video/BV1Ab4y1c7De")!).first == .openLiveBrowserLogin(URL(string: "https://www.bilibili.com/video/BV1Ab4y1c7De")!))
        }
        let visits = await cookies.visitorCalls, tries = await helper.runs.count
        #expect(visits == 1 && tries == 3, "One visit, two more tries")
    }

    @Test func withoutAProviderTheFailureIsReportedAsIs() async {
        let helper = ScriptedHelper([failure(.needsSiteCookies)])
        await #expect(throws: NativeLiveError.self) {
            _ = try await NativeLiveResolver.helperResolution(room: room("https://www.bilibili.com/video/BV1Ab4y1c7De"), capabilities: ytDLP, runner: helper)
        }
        let tries = await helper.runs.count
        #expect(tries == 1)
    }

    @Test func aMobileBilibiliPageAndADouyinSharePageReachTheHelperInItsOwnForm() async throws {
        let helper = ScriptedHelper([try success(), try success()])
        _ = try await NativeLiveResolver.helperResolution(room: room("https://m.bilibili.com/video/BV1Ab4y1c7De?p=2"), capabilities: ytDLP, runner: helper)
        _ = try await NativeLiveResolver.helperResolution(room: room("https://www.iesdouyin.com/share/video/7300000000000000001/?region=CN"), capabilities: ytDLP, runner: helper)
        let runs = await helper.runs
        #expect(runs[0].urlLine == "https://www.bilibili.com/video/BV1Ab4y1c7De?p=2")
        #expect(runs[1].urlLine == "https://www.douyin.com/video/7300000000000000001")
    }

    @Test func everyFailureOfAVideoPageIsWordedForTheVideo() async throws {
        for kind in [LiveToolFailureKind?.none, .offline, .regionBlocked, .membershipRequired, .unsupportedSite, .videoUnavailable, .drmProtected] {
            let helper = ScriptedHelper([failure(kind)])
            do {
                _ = try await NativeLiveResolver.helperResolution(room: room("https://www.douyin.com/video/7300000000000000001"), capabilities: ytDLP,
                                                                  runner: helper, cookieProvider: nil)
                Issue.record("must fail")
            } catch let error as NativeLiveError {
                #expect(!error.message.contains("直播") && !error.message.contains("房间"), "\(String(describing: kind)): \(error.message)")
                if kind != .drmProtected { #expect(error.message.contains("抖音"), "\(error.message)") }
            }
        }
    }

    @Test func anExhaustedTimeBudgetIsWordedForWhatWasAsked() async throws {
        let cases: [(String, [String], [String])] = [
            ("https://www.bilibili.com/video/BV1Ab4y1c7De", ["视频", "哔哩哔哩"], ["直播", "房间"]),
            ("https://example.com/some/page", ["网页"], ["直播", "房间"]),
            ("https://live.bilibili.com/1234567", ["直播"], [])
        ]
        for (page, has, hasNot) in cases {
            let helper = ScriptedHelper([try success()])
            do {
                _ = try await NativeLiveResolver.helperResolution(room: room(page), capabilities: ytDLP, runner: helper, timeBudget: -1)
                Issue.record("must fail: \(page)")
            } catch let error as NativeLiveError {
                #expect(error.category == .timeout, "\(page)")
                for word in has { #expect(error.message.contains(word), "\(page): \(error.message)") }
                for word in hasNot { #expect(!error.message.contains(word), "\(page): \(error.message)") }
            }
            let runs = await helper.runs.count
            #expect(runs == 0, "No helper run once the budget is gone")
        }
        FlayerL10n.$override.withValue(.en) {
            let message = LinkFailure.timeout(context: LinkContext(url: URL(string: "https://www.bilibili.com/video/BV1Ab4y1c7De")!)).message
            #expect(!FlayerLocalizationTests.hasCJK(message) && message.contains("video"), "\(message)")
        }
    }

    @Test func theOpeningLabelFollowsTheAddressKind() {
        func label(_ page: String) -> String { CenterIndicatorView.stageTitle(.resolvingRoom, addressKind: LinkClassifier.classify(URL(string: page)!)) }
        #expect(label("https://live.bilibili.com/1234567") == "正在解析直播间…")
        #expect(label("https://www.bilibili.com/video/BV1Ab4y1c7De") == "正在解析视频…")
        #expect(label("https://example.com/some/page") == "正在解析网页…")
        #expect(CenterIndicatorView.stageTitle(.resolvingRoom, addressKind: nil) == "正在解析直播间…", "No kind keeps the old text")
        #expect(CenterIndicatorView.stageTitle(.probingMedia, addressKind: .videoPage("bilibili")) == FL("正在分析媒体…"))
        // What the open waits for is said instead of the stage, and only while there is something to wait for.
        let note = FL("正在启动 QuarkFS…")
        #expect(CenterIndicatorView.stageTitle(.startingPlayback, addressKind: nil, note: note) == note)
        #expect(CenterIndicatorView.stageTitle(.startingPlayback, addressKind: nil, note: nil) == FL("即将开始播放…"))
        FlayerL10n.$override.withValue(.en) {
            #expect(label("https://www.bilibili.com/video/BV1Ab4y1c7De") == "Resolving video…" && label("https://example.com/some/page") == "Resolving web page…")
        }
    }

    @Test func anAnonymousAnswerSaysWhatQualityItOffers() async throws {
        let page = URL(string: "https://www.bilibili.com/video/BV1Ab4y1c7De")!
        let adapter = FixtureVideoAdapter()
        let helper = ScriptedHelper([try success(height: 480)])
        let resolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [adapter]), session: LiveHTTPSession(store: LiveSessionStore()),
                                          selector: LiveStreamSelector(probe: { _, _ in 1 }), cookieProvider: FakeCookies(),
                                          capabilities: ytDLP, runner: helper)
        let resolution = try await resolver.resolve(url: page, probe: false)
        #expect(resolution.warnings.contains { $0.contains("未登录") && $0.contains("480p") && $0.contains("哔哩哔哩") }, "\(resolution.warnings)")
    }
}

/// A page adapter that matches nothing, so the generic helper route is taken for the fixture page.
private struct FixtureVideoAdapter: LiveSiteAdapter {
    let platform = FlayerLivePlatformInfo(id: "fixture", displayName: "Fixture", brandColorHex: 0)
    func match(_ url: URL) -> FlayerLivePlatformMatch? { nil }
    func resolveRoom(_ match: FlayerLivePlatformMatch, session: LiveHTTPSession) async throws -> LiveRoomInfo { throw LiveResolverError.invalidURL }
    func fetchStreams(_ room: LiveRoomInfo, session: LiveHTTPSession) async throws -> [LiveStreamCandidate] { [] }
}
