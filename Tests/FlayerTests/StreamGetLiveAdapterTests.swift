import Foundation
import Testing
@testable import Flayer

@Suite("Optional StreamGet bridge privacy and protocol")
struct StreamGetLiveAdapterTests {
    @Test func optionalRegistrationRequiresOperationalHardenedHelper() async throws {
        let caps = try JSONSerialization.data(withJSONObject:["protocol":"flayer-streamget-v1","hardenedNetwork":true,"sharedCookiesDisabled":true,
                                                             "platforms":["kuaishou","acfun","yy","weibo"]])
        let bridge = StreamGetLiveBridge(executable:URL(fileURLWithPath:"/fixture/helper"),runner:StreamGetFixtureRunner(output:.init(stdout:caps,exitCode:0)))
        let registry = await LiveSiteRegistry.standard.enablingOptionalStreamGet(bridge:bridge)
        #expect(registry.adapters.filter { $0 is StreamGetLiveAdapter }.count == 4)
        let unavailable = StreamGetLiveBridge(executable:nil)
        let normal = await LiveSiteRegistry.standard.enablingOptionalStreamGet(bridge:unavailable)
        #expect(!normal.adapters.contains { $0 is StreamGetLiveAdapter })
    }
    @Test func requestURLAndCookieUsePrivateFileAndAreRemovedAfterResolve() async throws {
        let output = try JSONSerialization.data(withJSONObject:["ok":true,"is_live":true,"title":"Example", "formats":[
            ["format_id":"yy.OD.flv", "url":"https://cdn.example.com/video.flv?sign=SIGNED_TOKEN", "vcodec":"unknown", "acodec":"unknown"]
        ]])
        let runner = StreamGetFixtureRunner(output: .init(stdout:output,exitCode:0))
        let bridge = StreamGetLiveBridge(executable:URL(fileURLWithPath:"/fixture/flayer-streamget"),runner:runner)
        let result = try await bridge.resolve(url:URL(string:"https://www.yy.com/123?private=PAGE_SECRET")!,platformID:"yy",cookie:"session=COOKIE_SECRET")
        #expect(result.isLive)
        #expect(result.candidates.count == 1)
        #expect(result.candidates[0].url.host == "cdn.example.com")
        let request = await runner.request
        #expect(request?.contains("COOKIE_SECRET") == true)
        #expect(request?.contains("PAGE_SECRET") == true)
        let arguments = await runner.arguments
        #expect(!arguments.joined().contains("COOKIE_SECRET"))
        #expect(!arguments.joined().contains("PAGE_SECRET"))
        #expect(await runner.permissions == 0o600)
        #expect(await runner.usesRequestFileArguments)
        let path = await runner.path
        #expect(!FileManager.default.fileExists(atPath:path))
    }
    @Test func retiredCCIsNeverEnabledAndMissingOwnedWeiboSessionDoesNotLaunch() async throws {
        #expect(!StreamGetLiveBridge.platformIDs.contains("cc"))
        #expect(StreamGetLiveAdapter(platformID:"cc") == nil)
        let runner = StreamGetFixtureRunner(output:.init(stdout:Data(),exitCode:0))
        let bridge = StreamGetLiveBridge(executable:URL(fileURLWithPath:"/fixture/helper"),runner:runner)
        do {
            _ = try await bridge.resolve(url:URL(string:"https://weibo.com/l/wblive/p/show/123")!,platformID:"weibo")
            Issue.record("Weibo accepted a missing owned session")
        } catch let error as NativeLiveError { #expect(error.category == .liveLoginRequired) }
        #expect(await runner.arguments.isEmpty)
    }
    @Test func helperRawErrorIsNeverPublishedAndOfflineStatusIsPreserved() async throws {
        let failure = try JSONSerialization.data(withJSONObject:["ok":false,"error":["category":"liveLoginRequired","message":"https://cdn.example.com/?token=PRIVATE_COOKIE"]])
        let bridge = StreamGetLiveBridge(executable:URL(fileURLWithPath:"/fixture/helper"),runner:StreamGetFixtureRunner(output:.init(stdout:failure,exitCode:1)))
        do {
            _ = try await bridge.resolve(url:URL(string:"https://www.yy.com/123")!,platformID:"yy")
            Issue.record("Typed helper failure was accepted")
        } catch let error as NativeLiveError {
            #expect(error.category == .liveLoginRequired)
            #expect(!error.message.contains("PRIVATE_COOKIE"))
        }
        let offline = try JSONSerialization.data(withJSONObject:["ok":true,"is_live":false,"formats":[]])
        let second = StreamGetLiveBridge(executable:URL(fileURLWithPath:"/fixture/helper"),runner:StreamGetFixtureRunner(output:.init(stdout:offline,exitCode:0)))
        let result = try await second.resolve(url:URL(string:"https://www.yy.com/123")!,platformID:"yy")
        #expect(!result.isLive && result.candidates.isEmpty)
    }
}

private actor StreamGetFixtureRunner: LiveToolRunning {
    let output: LiveToolOutput
    var arguments: [String] = []
    var request: String?
    var permissions: Int?
    var path = ""
    var usesRequestFileArguments = false
    init(output: LiveToolOutput) { self.output = output }
    func run(executable:URL,arguments:[String],timeout:TimeInterval, privateDirectory: URL?) async throws -> LiveToolOutput {
        self.arguments = arguments
        if arguments == ["--capabilities"] { return output }
        path = arguments.last ?? ""
        request = try String(contentsOfFile:path)
        permissions = (try FileManager.default.attributesOfItem(atPath:path)[.posixPermissions] as? NSNumber)?.intValue
        usesRequestFileArguments = arguments.first == "--request-file" && arguments.count == 2
        return output
    }
}
