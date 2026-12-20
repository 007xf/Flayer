import Foundation
import Testing
@testable import Flayer

@MainActor
@Suite("YouTube browser account state")
struct YouTubeBrowserAccountModelTests {
    private actor Runner: LiveToolRunning {
        let holdFirstCall: Bool
        private(set) var callCount = 0
        private(set) var firstCallWasCancelled = false
        private var completion: CheckedContinuation<Void, Never>?
        private var started: CheckedContinuation<Void, Never>?

        init(holdFirstCall: Bool = false) {
            self.holdFirstCall = holdFirstCall
        }

        func run(executable: URL, arguments: [String], timeout: TimeInterval, privateDirectory: URL?) async throws -> LiveToolOutput {
            callCount += 1
            if callCount == 1, holdFirstCall {
                await withCheckedContinuation { continuation in
                    completion = continuation
                    started?.resume()
                    started = nil
                }
                firstCallWasCancelled = Task.isCancelled
                // Deliberately return an outdated result even after cancellation.
                return LiveToolOutput(stdout: Data(), exitCode: 1)
            }
            return LiveToolOutput(stdout: Data(YouTubeBrowserSessionCheck.successMarker.utf8), exitCode: 0)
        }

        func waitForFirstCall() async {
            guard callCount == 0 else { return }
            await withCheckedContinuation { started = $0 }
        }

        func finishFirstCall() {
            let continuation = completion
            completion = nil
            continuation?.resume()
        }
    }

    private let timestamp = Date(timeIntervalSince1970: 172_800)

    private func model(runner: Runner) -> YouTubeBrowserAccountModel {
        let checker = YouTubeBrowserSessionCheck(executable: URL(fileURLWithPath: "/fixture/yt-dlp"), runner: runner)
        return YouTubeBrowserAccountModel(checker: checker, now: { timestamp })
    }

    @Test func onlyYouTubeRoutesItsRowSignInDirectlyToTheBrowser() {
        #expect(LoginPlatforms.all.filter(\.usesGoogleSignIn).map(\.id) == ["youtube"])
    }

    @Test func theRowReflectsTheCurrentBrowserChoiceAndStoresOnlyACompletedCheck() async {
        let runner = Runner()
        let model = model(runner: runner)
        #expect(model.state == .optInRequired)
        #expect(!model.canCheck)
        await model.check()

        var setting = GoogleBrowserLoginSetting(enabled: true, confirmedNoticeVersion: 1)
        model.update(setting: setting, defaultBrowser: .chrome)
        #expect(model.state == .optInRequired)
        #expect(!model.canCheck)
        await model.check()
        setting.confirmedNoticeVersion = GoogleBrowserLoginSetting.currentNoticeVersion
        model.update(setting: setting, defaultBrowser: nil)
        #expect(model.state == .browserUnavailable)
        #expect(!model.canCheck)
        await model.check()
        #expect(await runner.callCount == 0)

        setting.chosen = .chrome
        model.update(setting: setting, defaultBrowser: nil)
        #expect(model.state == .notChecked)
        #expect(model.canCheck)
        await model.check()
        let checked = YouTubeBrowserAccountModel.State.checked(.init(outcome: .signedIn, checkedAt: timestamp))
        #expect(model.state == checked)
        #expect(await runner.callCount == 1)
        model.update(setting: setting, defaultBrowser: .safari)
        #expect(model.state == checked, "the system default is irrelevant to an explicit choice")

        setting.enabled = false
        model.update(setting: setting, defaultBrowser: .safari)
        #expect(model.state == .optInRequired)
        setting.enabled = true
        model.update(setting: setting, defaultBrowser: .safari)
        #expect(model.state == .notChecked, "enabling again requires a fresh check")
    }

    @Test func aBrowserChangeDiscardsTheOldCheckAndRepeatedClicksDoNotStartAnother() async {
        let runner = Runner(holdFirstCall: true)
        let model = model(runner: runner)
        let setting = GoogleBrowserLoginSetting(enabled: true, confirmedNoticeVersion: GoogleBrowserLoginSetting.currentNoticeVersion)
        model.update(setting: setting, defaultBrowser: .chrome)
        let firstCheck = Task { await model.check() }
        await runner.waitForFirstCall()
        #expect(model.state == .checking)
        #expect(!model.canCheck)
        await model.check()
        #expect(await runner.callCount == 1)

        model.update(setting: setting, defaultBrowser: .firefox)
        #expect(model.state == .notChecked)
        await model.check()
        let checked = YouTubeBrowserAccountModel.State.checked(.init(outcome: .signedIn, checkedAt: timestamp))
        #expect(model.state == checked)
        await runner.finishFirstCall()
        await firstCheck.value
        #expect(await runner.firstCallWasCancelled)
        #expect(await runner.callCount == 2)
        #expect(model.state == checked)
    }

    @Test func theYouTubeRowShowsTheBrowserResultAndFallsBackToItsOwnStoreState() async {
        let model = model(runner: Runner())
        #expect(model.youTubeRowStatus(ownStoreSignedIn: false).text == FL("未登录"))
        #expect(model.youTubeRowStatus(ownStoreSignedIn: true).text == FL("已登录"))
        let setting = GoogleBrowserLoginSetting(enabled: true, confirmedNoticeVersion: GoogleBrowserLoginSetting.currentNoticeVersion, chosen: .chrome)
        model.update(setting: setting, defaultBrowser: nil)
        await model.check()
        let signedIn = model.youTubeRowStatus(ownStoreSignedIn: false)
        #expect(signedIn.text == FL("已通过浏览器登录") && signedIn.detail == nil)
        model.notePlaybackFailure(.keychainAccess)
        let failed = model.youTubeRowStatus(ownStoreSignedIn: true)
        #expect(failed.text == FL("已登录") && failed.detail == BrowserCookieReadFailure.keychainAccess.message)
        #expect(model.youTubeRowStatus(ownStoreSignedIn: false).text == FL("读取失败"))
        #expect(model.state == .checked(.init(outcome: .cookieStoreUnreadable(.keychainAccess), checkedAt: timestamp)))
    }

    @Test func aPlaybackFailureIsIgnoredWhileTheOptionIsOffOrACheckRuns() async {
        let runner = Runner(holdFirstCall: true)
        let model = model(runner: runner)
        model.notePlaybackFailure(.unknown)
        #expect(model.state == .optInRequired)
        model.update(setting: .init(enabled: true, confirmedNoticeVersion: GoogleBrowserLoginSetting.currentNoticeVersion, chosen: .chrome), defaultBrowser: nil)
        let check = Task { await model.check() }
        await runner.waitForFirstCall()
        model.notePlaybackFailure(.unknown)
        #expect(model.state == .checking)
        await runner.finishFirstCall()
        await check.value
    }
}
