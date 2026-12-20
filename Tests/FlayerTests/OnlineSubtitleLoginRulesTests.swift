import Foundation
import Testing
@testable import Flayer

/// The account rows of 设置 › 字幕: the sign-in and sign-out rules and the controller, on fake services (no keychain, no network).
@Suite("Online subtitle login rules", .serialized)
@MainActor struct OnlineSubtitleLoginRulesTests {
    /// What the fake services did, and what they answer.
    @MainActor final class Fake {
        var token = false
        var signInError: Error?
        var signOutError: Error?
        /// A failing sign-out that still cleared the local token (the back end clears it first).
        var signOutClearsToken = true
        var signInCalls: [(String, String)] = []
        var signOutCalls = 0
        var hasTokenReads = 0
        var gate: CheckedContinuation<Void, Never>?
        var holdsSignIn = false

        var services: OnlineSubtitleLoginServices {
            OnlineSubtitleLoginServices(
                signIn: { [self] user, password in
                    signInCalls.append((user, password))
                    if holdsSignIn { await withCheckedContinuation { gate = $0 } }
                    if let signInError { throw signInError }
                    token = true
                },
                signOut: { [self] in
                    signOutCalls += 1
                    if signOutClearsToken { token = false }
                    if let signOutError { throw signOutError }
                },
                hasToken: { [self] in hasTokenReads += 1; return token })
        }
        func release() { gate?.resume(); gate = nil }
    }

    private func controller(_ fake: Fake) -> OnlineSubtitleLoginController { OnlineSubtitleLoginController(services: fake.services) }

    @Test func signInIsAvailableOnlyWithBothFieldsAndNothingRunning() {
        #expect(!OnlineSubtitleLoginRules.canSignIn(username: "", password: "x", busy: false))
        #expect(!OnlineSubtitleLoginRules.canSignIn(username: "   ", password: "x", busy: false))
        #expect(!OnlineSubtitleLoginRules.canSignIn(username: "demo", password: "", busy: false))
        #expect(!OnlineSubtitleLoginRules.canSignIn(username: "demo", password: "x", busy: true))
        #expect(OnlineSubtitleLoginRules.canSignIn(username: " demo ", password: " x ", busy: false))
    }

    @Test func thePasswordIsClearedAtOnceAndTheNameIsClearedOnSuccess() async {
        let fake = Fake(); fake.holdsSignIn = true
        let login = controller(fake)
        login.username = "  demo  "; login.password = "pw 1"
        login.signIn()
        #expect(login.password.isEmpty && login.progress == .signingIn && login.busy)
        #expect(!login.canSignIn)
        while fake.gate == nil { await Task.yield() }
        // A second press while one runs does nothing.
        login.password = "other"; login.signIn()
        #expect(fake.signInCalls.count == 1)
        fake.release()
        await login.task?.value
        #expect(fake.signInCalls.first?.0 == "demo" && fake.signInCalls.first?.1 == "pw 1")
        #expect(login.hasToken && login.username.isEmpty && login.progress == .idle)
        #expect(login.status == FL("登录令牌已保存到钥匙串"))
    }

    @Test(arguments: [OpenSubtitlesRESTError.invalidCredentials, .network, .rateLimited, .credentialUnavailable])
    func aFailedSignInReportsTheErrorWithoutTheInput(_ error: OpenSubtitlesRESTError) async {
        let fake = Fake(); fake.signInError = error
        let login = controller(fake)
        login.username = "demo-user"; login.password = "s3cret-pw"
        login.signIn()
        await login.task?.value
        let note = login.status ?? ""
        #expect(note == FL("登录失败：\(error.localizedDescription)"))
        #expect(!note.contains("demo-user") && !note.contains("s3cret-pw"))
        #expect(login.username == "demo-user" && login.password.isEmpty && !login.hasToken && login.progress == .idle)
    }

    @Test func aSupersededSignInIsNotAWrongPassword() async {
        let fake = Fake(); fake.signInError = CancellationError()
        let login = controller(fake)
        login.username = "demo"; login.password = "pw"
        login.signIn()
        await login.task?.value
        #expect(login.status == nil)
        #expect(login.progress == .idle && !login.hasToken)
        #expect(OnlineSubtitleLoginRules.signInFailure(CancellationError()) == nil)
        // The form shows the real state: when a newer sign-in did save the token, it shows.
        fake.token = true
        let second = controller(fake)
        second.refresh()
        #expect(second.hasToken)
    }

    @Test func aSignOutThatWorkedSaysTheLocalTokenIsCleared() async {
        let fake = Fake(); fake.token = true
        let login = controller(fake); login.refresh()
        #expect(login.hasToken)
        login.signOut()
        #expect(login.progress == .signingOut)
        await login.task?.value
        #expect(!login.hasToken && login.status == FL("已清除本机的登录令牌"))
    }

    @Test func aSignOutWhoseServerSideFailedStillClearedTheLocalToken() async {
        let fake = Fake(); fake.token = true; fake.signOutError = OpenSubtitlesRESTError.network
        let login = controller(fake); login.refresh()
        login.signOut()
        await login.task?.value
        #expect(!login.hasToken)
        #expect(login.status == FL("已清除本机的登录令牌，但 OpenSubtitles 端的退出没有完成。"))
    }

    @Test(arguments: [OpenSubtitlesRESTError.credentialUnavailable, .network])
    func aSignOutThatLeftTheTokenInTheKeychainIsAFailureNotACleanUp(_ error: OpenSubtitlesRESTError) async {
        let fake = Fake(); fake.token = true; fake.signOutClearsToken = false; fake.signOutError = error
        let login = controller(fake); login.refresh()
        login.signOut()
        await login.task?.value
        #expect(login.hasToken)
        let note = login.status ?? ""
        #expect(note == FL("退出登录失败：\(error.localizedDescription)"))
        #expect(!note.contains(FL("已清除本机的登录令牌")))
    }

    @Test func aKeychainErrorIsAFailureEvenWhenTheTokenReadsAsGone() {
        let note = OnlineSubtitleLoginRules.signOutNote(error: OpenSubtitlesRESTError.credentialUnavailable, tokenStillSaved: false)
        #expect(note == FL("退出登录失败：\(OpenSubtitlesRESTError.credentialUnavailable.localizedDescription)"))
        #expect(OnlineSubtitleLoginRules.signOutNote(error: CancellationError(), tokenStillSaved: false) == nil)
    }

    @Test func noTextEverClaimsASignOutAtOpenSubtitlesOrACopiedToken() async {
        var notes: [String] = []
        for error in [nil, OpenSubtitlesRESTError.network, .credentialUnavailable] as [Error?] {
            for stillSaved in [false, true] { notes.append(OnlineSubtitleLoginRules.signOutNote(error: error, tokenStillSaved: stillSaved) ?? "") }
        }
        for error in [OpenSubtitlesRESTError.invalidCredentials, .network, .rateLimited, .credentialUnavailable] {
            notes.append(OnlineSubtitleLoginRules.signInFailure(error) ?? "")
        }
        for note in notes {
            #expect(!note.contains("已从 OpenSubtitles 注销") && !note.contains("已转存") && !note.contains("账号已验证"))
        }
    }

    @Test func onlyFailuresUseTheWarningColourEvenIfTheLocalTokenWasCleared() async {
        let fake = Fake()
        let login = controller(fake)
        login.username = "demo"
        for error in [OpenSubtitlesRESTError.invalidCredentials, .network] {
            fake.signInError = error
            login.password = "pw"
            login.signIn()
            await login.task?.value
            #expect(login.note?.warningColor == FlayerPalette.warning)
        }
        fake.signInError = nil
        login.password = "pw"
        login.signIn()
        await login.task?.value
        #expect(login.status != nil && login.note?.warningColor == nil)

        for error in [OpenSubtitlesRESTError.credentialUnavailable, .network] {
            fake.signOutClearsToken = error == .network
            fake.signOutError = error
            login.signOut()
            await login.task?.value
            #expect(login.note?.warningColor == FlayerPalette.warning)
            #expect(login.hasToken == !fake.signOutClearsToken)
        }
        fake.token = true
        login.refresh()
        fake.signOutError = nil
        login.signOut()
        await login.task?.value
        #expect(login.status != nil && login.note?.warningColor == nil)
    }

    @Test func cancellationNeverKeepsAStaleWarningAndSnapshotsUseTheSameColour() async {
        let fake = Fake()
        let snapshot = OnlineSubtitleLoginSnapshot(username: "demo", status: "x", statusIsWarning: true)
        let login = OnlineSubtitleLoginController(services: fake.services, snapshot: snapshot)
        #expect(login.note?.warningColor == FlayerPalette.warning)
        fake.signInError = CancellationError()
        login.password = "pw"
        login.signIn()
        #expect(login.note == nil)
        await login.task?.value
        #expect(login.note == nil)
        #expect(fake.signInCalls.count == 1)
    }

    @Test func theGUIIsolationModeDrawsNoRowsAndReadsNoKeychain() {
        #expect(!OnlineSubtitleLoginRules.showsAccountRows(isolated: true, isSnapshot: false))
        #expect(OnlineSubtitleLoginRules.showsAccountRows(isolated: false, isSnapshot: false))
        #expect(OnlineSubtitleLoginRules.showsAccountRows(isolated: true, isSnapshot: true))
        let fake = Fake()
        let login = controller(fake)
        #expect(fake.hasTokenReads == 0, "building the controller must not read the keychain")
        #expect(!login.hasToken && login.status == nil)
    }

    @Test func aSnapshotShowsItsStateWithoutServices() {
        let fake = Fake()
        let login = OnlineSubtitleLoginController(services: fake.services, snapshot: .init(hasToken: true, username: "demo", progress: .signingIn, status: "x"))
        #expect(login.hasToken && login.username == "demo" && login.progress == .signingIn && login.status == "x")
        #expect(fake.hasTokenReads == 0 && fake.signInCalls.isEmpty)
    }
}
