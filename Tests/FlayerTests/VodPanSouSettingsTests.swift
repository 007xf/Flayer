import Foundation
import Testing
@testable import Flayer

private struct SettingsProbeVault: VodPanSouTokenStoring {
    var readFails = false
    func read(for endpoint: VodPanSouEndpoint) throws -> VodPanSouToken? {
        if readFails { throw VodPanSouError.credentialUnavailable }
        return nil
    }
    func set(_ token: VodPanSouToken?, for endpoint: VodPanSouEndpoint) throws {}
    func remove(_ rejected: VodPanSouToken, for endpoint: VodPanSouEndpoint) throws {}
}

private struct SettingsProbeOffline: VodPanSouTransporting {
    func exchange(_ request: URLRequest, limit: Int) async throws -> VodPanSouReply {
        throw URLError(.notConnectedToInternet)
    }
}

/// The injected session/owner lifetime tests are already in VodPanSouConnectionTests (foundation).
@MainActor
@Suite("PanSou settings controls")
struct VodPanSouSettingsTests {
    typealias Rules = VodPanSouSettingsRules

    @Test func testResultTextFollowsTheAuthFlag() {
        #expect(Rules.testText(false) == FL("连接正常。这个服务不需要登录。"))
        #expect(Rules.testText(true) == FL("连接正常。这个服务需要登录，请在下面填写用户名和密码。"))
        #expect(Rules.testText(nil) == FL("连接正常。"))
        #expect(Rules.testText(nil, auth: .notRequired) == Rules.testText(false))
    }

    @Test func signInErrorsMapToText() {
        #expect(Rules.signInError(.unauthenticated) == FL("PanSou 没有接受这组用户名和密码。"))
        #expect(Rules.signInError(.forbidden) == Rules.signInError(.unauthenticated))
        #expect(Rules.signInError(.invalidInput) == FL("请填写用户名和密码。"))
        #expect(Rules.signInError(.network) == FL("无法连接服务"))
    }

    @Test func thePasswordIsClearedAfterEveryAttempt() async {
        let draft = FlayerLocal("fixture")
        await Rules.signIn(password: draft) { text in #expect(text == "fixture") }
        #expect(draft.value.isEmpty)
        draft.value = "fixture-2"
        do {
            try await Rules.signIn(password: draft) { text in
                #expect(text == "fixture-2")
                throw VodPanSouError.forbidden
            }
            Issue.record("A failed sign-in must not look like a success")
        } catch { #expect((error as? VodPanSouError) == .forbidden) }
        #expect(draft.value.isEmpty)
        draft.value = "fixture-3"
        do {
            try await Rules.signIn(password: draft) { _ in throw CancellationError() }
            Issue.record("Cancellation must be preserved")
        } catch { #expect(error is CancellationError) }
        #expect(draft.value.isEmpty)
    }

    @Test func theAuthAreaAppearsOnlyWhenNeeded() {
        let date = Date(timeIntervalSince1970: 1_797_840_000)
        let states: [VodPanSouAuthState?] = [nil, .signedOut, .signedIn(expiresAt: date), .notRequired]
        for state in states {
            for flag: Bool? in [nil, false, true] {
                #expect(Rules.area(saved: false, required: flag, auth: state) == .hidden)
            }
        }
        #expect(Rules.area(saved: true, required: nil, auth: nil) == .hidden)
        #expect(Rules.area(saved: true, required: true, auth: nil) == .signedOut)
        #expect(Rules.area(saved: true, required: nil, auth: .signedOut) == .signedOut)
        #expect(Rules.area(saved: true, required: nil, auth: .signedIn(expiresAt: date)) == .signedIn(date))
        #expect(Rules.area(saved: true, required: false, auth: nil) == .notRequired)
        #expect(Rules.area(saved: true, required: nil, auth: .notRequired) == .notRequired)
    }

    @Test func revisitingTheFormReportsOnlyANewCredentialReadFailure() async throws {
        let dir = try ArtworkTestSupport.scratchFolder("pansou-settings-auth-warning")
        defer { try? FileManager.default.removeItem(at: dir) }
        let preferences = FlayerPreferencesStore(fileURL: dir.appendingPathComponent("prefs.json"))
        preferences.value.vodEnabled = true
        try preferences.setVodFeature(.panSou, enabled: true)
        try preferences.setVodPanSouEndpoint("https://service.example.invalid")
        let failedHealth = VodPanSouConnection(preferences: { preferences },
                                               vault: SettingsProbeVault(), transport: SettingsProbeOffline())
        await failedHealth.test()
        let oldError = try #require(failedHealth.lastError)
        let oldWarning = await Rules.refreshAuthWarning(failedHealth)
        #expect(oldWarning == nil, "the new form must not present a previous connection-test error as a sign-in warning")
        #expect(failedHealth.lastError == oldError)

        let failedRead = VodPanSouConnection(preferences: { preferences },
                                             vault: SettingsProbeVault(readFails: true), transport: SettingsProbeOffline())
        #expect(failedRead.lastError == nil)
        let newWarning = await Rules.refreshAuthWarning(failedRead)
        #expect(failedRead.lastError == .credentialUnavailable)
        #expect(newWarning == VodPanSouError.credentialUnavailable.errorDescription)
    }

    @Test(arguments: [false, true], [false, true])
    func theFieldsNeedBothSwitches(_ master: Bool, _ panSou: Bool) {
        var preferences = FlayerPreferences()
        preferences.vodEnabled = master
        preferences.setVodOptIn(.panSou, to: panSou)
        #expect(Rules.showsFields(preferences) == (master && panSou))
    }

    @Test func expiryDateUsesTheInterfaceLanguage() {
        let expiry = Date(timeIntervalSince1970: 1_797_840_000)
        FlayerL10n.$override.withValue(.en) { #expect(Rules.expiryDate(expiry).contains("December")) }
        FlayerL10n.$override.withValue(.de) { #expect(Rules.expiryDate(expiry).contains("Dezember")) }
    }

    @Test func saveIsDisabledForAnUnchangedOrEmptyAddress() {
        let saved = "https://service.example.invalid"
        #expect(!Rules.canSave(saved, saved: saved))
        #expect(!Rules.canSave(" \(saved) ", saved: saved))
        #expect(!Rules.canSave("", saved: saved))
        #expect(!Rules.canSave("  \n\t", saved: ""))
        #expect(Rules.canSave(saved, saved: ""))
        #expect(Rules.canSave("https://other.example.invalid", saved: saved))
    }

    @Test func returnWhileComposingDoesNothing() {
        var calls = 0
        Rules.submit(composing: true, enabled: true) { calls += 1 }
        Rules.submit(composing: false, enabled: false) { calls += 1 }
        #expect(calls == 0)
        Rules.submit(composing: false, enabled: true) { calls += 1 }
        #expect(calls == 1)
    }
}
