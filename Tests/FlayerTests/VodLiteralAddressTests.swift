import Foundation
import Testing
@testable import Flayer

@Suite("VOD literal address boundary; no connections")
struct VodLiteralAddressTests {
    @Test(arguments: [
        "localhost", "x.localhost", "10.0.0.1.", "0.0.0.0", "127.0.0.1", "169.254.1.1", "10.0.0.1", "172.31.0.1", "192.168.0.1",
        "100.64.0.1", "198.18.0.1", "192.0.0.1", "192.0.2.1", "198.51.100.1", "203.0.113.1",
        "224.0.0.1", "255.255.255.255", "[::]", "[::1]", "[fe80::1]", "[fd00::1]",
        "[ff02::1]", "[2001:db8::1]", "[::ffff:10.0.0.1]", "[64:ff9b::a00:1]", "[2002:0a00:0001::1]",
        "2130706433", "0x7f000001", "0177.0.0.1", "127.1", "167772161", "0x0a000001", "012.0.0.1", "10.1"
    ])
    func privateAndAmbiguousLiteralsDoNotInheritTrustFromTheStream(_ host: String) throws {
        let target = try #require(URL(string: "https://\(host)/sample"))
        let source = try #require(URL(string: "https://catalog.example.invalid"))
        let local = try #require(URL(string: "https://127.0.0.1"))
        let previous = try #require(URL(string: "https://cdn.example.invalid/a"))
        #expect(!VodProbe.isAllowedFetchURL(target, initialURL: source, previousURL: previous))
        #expect(VodProbe.isAllowedFetchURL(target, initialURL: local, previousURL: previous))
    }

    @Test(arguments: ["8.8.8.8", "[2001:4860:4860::8888]"])
    func publicLiteralsStayEligibleWithoutOpeningAConnection(_ host: String) throws {
        let source = try #require(URL(string: "https://catalog.example.invalid"))
        let candidate = try #require(URL(string: "https://\(host)/sample"))
        #expect(VodProbe.isAllowedFetchURL(candidate, initialURL: source))
    }

    @Test func previousHopMustBeEligibleUnderTheSameConfiguredSource() throws {
        let publicSource = try #require(URL(string: "https://catalog.example.invalid"))
        let publicNext = try #require(URL(string: "https://cdn.example.invalid/sample"))
        let nonPublic = try #require(URL(string: "https://192.0.2.1"))
        let plain = try #require(URL(string: "http://cdn.example.invalid/sample"))
        #expect(!VodProbe.isAllowedFetchURL(plain, initialURL: publicSource))
        #expect(!VodProbe.isAllowedFetchURL(publicNext, initialURL: publicSource, previousURL: nonPublic))
        #expect(VodProbe.isAllowedFetchURL(publicNext, initialURL: nonPublic, previousURL: nonPublic))
    }

    @Test func publicCDNAndPrivateSourceRedirectKeepTheirOwnPolicies() throws {
        let reference = try #require(URL(string: "https://catalog.example.invalid"))
        let local = try #require(URL(string: "https://192.168.1.1"))
        let previous = try #require(URL(string: "https://cdn.example.invalid/video"))
        let next = try #require(URL(string: "https://127.0.0.1/segment"))
        #expect(VodProbe.isAllowedFetchURL(previous, initialURL: reference))
        #expect(!VodProbe.isAllowedFetchURL(next, initialURL: reference, previousURL: previous))
        #expect(VodProbe.isAllowedFetchURL(next, initialURL: local, previousURL: previous))
        let downgrade = try #require(URL(string: "http://cdn.example.invalid/segment"))
        #expect(!VodProbe.isAllowedFetchURL(downgrade, initialURL: local, previousURL: previous))
    }
}
