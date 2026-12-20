import Foundation
import Testing
@testable import Flayer

@Suite("Offline grant rules")
struct OfflineGrantRulesTests {
    private func server(_ address: String, user: String = "") -> FlayerWebDAVServer {
        FlayerWebDAVServer(name: "Home WebDAV", baseURL: URL(string: address)!, userName: user)
    }

    @Test func anAddressAllowsExportOnlyOverHttpsOrOnThisMachinesLoopback() {
        #expect(OfflineGrantRules.addressAllowsExport("https://dav.example.com/dav"))
        #expect(OfflineGrantRules.addressAllowsExport("http://127.0.0.1:8686/dav"))
        #expect(OfflineGrantRules.allowsExport(baseURL: URL(string: "http://[::1]:8080/dav")!))
        #expect(!OfflineGrantRules.addressAllowsExport("http://192.168.1.20/dav"), "http on the local network")
        #expect(!OfflineGrantRules.addressAllowsExport("http://nas.local/dav"))
        #expect(!OfflineGrantRules.addressAllowsExport("not an address"))
    }

    @Test func anAddressWithUserInfoOrAQueryIsRefused() {
        #expect(!OfflineGrantRules.addressAllowsExport("https://user:secret@dav.example.com/dav"))
        #expect(!OfflineGrantRules.addressAllowsExport("https://dav.example.com/dav?token=abc"))
        #expect(!OfflineGrantRules.allowsExport(baseURL: URL(string: "https://dav.example.com/dav#part")!))
        #expect(!OfflineGrantRules.allowsExport(baseURL: URL(string: "https://dav.example.com/a%2Fb")!), "an encoded separator")
    }

    @Test func aSignInNameNeedsHttpsAndHasNoColon() {
        #expect(OfflineGrantRules.allowsExport(baseURL: URL(string: "https://dav.example.com/dav")!, userName: "fixture"))
        #expect(!OfflineGrantRules.allowsExport(baseURL: URL(string: "http://127.0.0.1:8686/dav")!, userName: "fixture"), "a password never goes over http")
        #expect(OfflineGrantRules.allowsExport(baseURL: URL(string: "http://127.0.0.1:8686/dav")!, userName: "  "))
        #expect(!OfflineGrantRules.allowsExport(baseURL: URL(string: "https://dav.example.com/dav")!, userName: "a:b"))
        #expect(!OfflineGrantRules.allowsExport(baseURL: URL(string: "https://dav.example.com/dav")!, userName: String(repeating: "x", count: 257)))
    }

    @Test func thePikPakServerHasNoGrantRowAndNoFormRow() {
        let pikPak = FlayerWebDAVServer(name: "PikPak", baseURL: URL(string: FlayerWebDAVServer.pikPakAddress)!, userName: "fixture")
        #expect(pikPak.isPikPak)
        #expect(!OfflineGrantRules.rowIsPresent(offlineOn: true, isPikPak: true))
        #expect(OfflineGrantRules.rowState(offlineOn: true, server: pikPak, isGranted: false) == .absent)
        #expect(OfflineGrantRules.formState(offlineOn: true, isPikPak: true, address: pikPak.baseURL.absoluteString, userName: "") == .absent)
        #expect(OfflineGrantRules.server(containing: pikPak.baseURL.appendingPathComponent("a.mp4"), in: [pikPak]) == nil, "an episode there is never prefetched")
    }

    @Test func theRowsAreAbsentWithTheSwitchOff() {
        let home = server("https://dav.example.com/dav", user: "fixture")
        #expect(OfflineGrantRules.rowState(offlineOn: false, server: home, isGranted: true) == .absent)
        #expect(OfflineGrantRules.formState(offlineOn: false, isPikPak: false, address: "https://dav.example.com/dav", userName: "") == .absent)
    }

    @Test func aSavedServerShowsItsChoiceOrTheHttpsNote() {
        let home = server("https://dav.example.com/dav", user: "fixture")
        #expect(OfflineGrantRules.rowState(offlineOn: true, server: home, isGranted: false) == .switchRow(isOn: false))
        #expect(OfflineGrantRules.rowState(offlineOn: true, server: home, isGranted: true) == .switchRow(isOn: true))
        let lan = server("http://192.168.1.20/dav")
        #expect(OfflineGrantRules.rowState(offlineOn: true, server: lan, isGranted: true) == .needsHTTPS)
    }

    @Test func theFormStateFollowsTheTypedAddress() {
        #expect(OfflineGrantRules.formState(offlineOn: true, isPikPak: false, address: "", userName: "") == .available, "nothing typed yet: no warning")
        #expect(OfflineGrantRules.formState(offlineOn: true, isPikPak: false, address: "https://dav.example.com/dav", userName: "") == .available)
        #expect(OfflineGrantRules.formState(offlineOn: true, isPikPak: false, address: "http://192.168.1.20/dav", userName: "") == .needsHTTPS)
        #expect(OfflineGrantRules.formState(offlineOn: true, isPikPak: false, address: "http://127.0.0.1:8686/", userName: "fixture") == .needsHTTPS)
        #expect(OfflineGrantRules.formWantsGrant(isOn: true, state: .available))
        #expect(!OfflineGrantRules.formWantsGrant(isOn: true, state: .needsHTTPS), "an address that cannot export never gets the grant, whatever the switch says")
        #expect(!OfflineGrantRules.formWantsGrant(isOn: false, state: .available))
        #expect(!OfflineGrantRules.formWantsGrant(isOn: true, state: .absent))
    }

    @Test func anEpisodeFindsTheSavedServerItLiesIn() {
        let home = server("https://dav.example.com/dav", user: "fixture"), other = server("https://dav.example.org/dav")
        let url = URL(string: "https://dav.example.com/dav/Series/E01.mp4")!
        #expect(OfflineGrantRules.server(containing: url, in: [other, home])?.id == home.id)
        #expect(OfflineGrantRules.server(containing: URL(fileURLWithPath: "/fixture/E01.mp4"), in: [home]) == nil)
        #expect(OfflineGrantRules.server(containing: URL(string: "https://dav.example.com/elsewhere/E01.mp4")!, in: [home]) == nil)
    }
}
