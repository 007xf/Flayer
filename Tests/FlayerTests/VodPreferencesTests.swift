import Foundation
import Testing
@testable import Flayer

@Suite("VOD preferences and source validation")
struct VodPreferencesTests {
    @Test func defaultsHaveVodDisabledAndNoBuiltInSources() {
        let prefs = FlayerPreferences()
        #expect(prefs.vodEnabled == false)
        #expect(prefs.vodSources.isEmpty)
    }

    @Test func legacyPreferencesWithoutVodKeysDecodeCleanly() throws {
        let legacyJSON = """
        {
          "version": 1,
          "resumePlayback": true,
          "persistHistory": true
        }
        """
        let decoded = try JSONDecoder().decode(FlayerPreferences.self, from: Data(legacyJSON.utf8))
        #expect(decoded.vodEnabled == false)
        #expect(decoded.vodSources.isEmpty)
        #expect(decoded.resumePlayback == true)
    }

    @Test func lossyDecodingDropsMalformedAndDuplicateNormalizedSourcesWhileKeepingValidOrder() throws {
        let sourceA = try VodSource(name: "示例源 A", address: "https://a.example.invalid/")
        let sourceB = try VodSource(name: "示例源 B", address: "http://b.example.invalid:8080/api.php/provide/vod/", enabled: false)
        let validA = try JSONSerialization.jsonObject(with: JSONEncoder().encode(sourceA))
        let validB = try JSONSerialization.jsonObject(with: JSONEncoder().encode(sourceB))
        let duplicateID: [String: Any] = [
            "id": sourceA.id.uuidString,
            "name": "Duplicate ID",
            "baseURL": "https://dup.example.invalid",
            "enabled": true,
        ]
        // Same normalized address as sourceA (`:443` + `/api.php/provide/vod/` + uppercase host).
        let duplicateNormalizedAddress: [String: Any] = [
            "id": UUID().uuidString,
            "name": "Duplicate Address",
            "baseURL": "https://A.Example.Invalid:443/api.php/provide/vod/",
            "enabled": true,
        ]
        let badScheme: [String: Any] = [
            "id": UUID().uuidString,
            "name": "Bad Scheme",
            "baseURL": "ftp://bad.example.invalid",
            "enabled": true,
        ]
        let userInfo: [String: Any] = [
            "id": UUID().uuidString,
            "name": "User Info",
            "baseURL": "https://user:pass@bad.example.invalid",
            "enabled": true,
        ]
        let payload: [String: Any] = [
            "vodEnabled": true,
            "vodSources": ["not-an-object", badScheme, validA, duplicateID, duplicateNormalizedAddress, userInfo, validB],
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        let decoded = try JSONDecoder().decode(FlayerPreferences.self, from: data)
        #expect(decoded.vodEnabled == true)
        #expect(decoded.vodSources == [sourceA, sourceB])
        #expect(decoded.vodSources.map(\.enabled) == [true, false])
    }

    @Test func addressValidationAcceptsBareOriginsApiPathsAndIPv6() throws {
        let cases: [(input: String, expectedBase: String, expectedEndpoint: String)] = [
            ("a.example.invalid", "https://a.example.invalid", "https://a.example.invalid/api.php/provide/vod/"),
            ("a.example.invalid/", "https://a.example.invalid", "https://a.example.invalid/api.php/provide/vod/"),
            ("https://A.Example.Invalid:443/", "https://a.example.invalid", "https://a.example.invalid/api.php/provide/vod/"),
            ("http://a.example.invalid:80/", "http://a.example.invalid", "http://a.example.invalid/api.php/provide/vod/"),
            ("http://127.0.0.1:9001/", "http://127.0.0.1:9001", "http://127.0.0.1:9001/api.php/provide/vod/"),
            ("localhost:8080", "https://localhost:8080", "https://localhost:8080/api.php/provide/vod/"),
            ("::1", "https://[::1]", "https://[::1]/api.php/provide/vod/"),
            ("::1/", "https://[::1]", "https://[::1]/api.php/provide/vod/"),
            ("::1/api.php/provide/vod/", "https://[::1]", "https://[::1]/api.php/provide/vod/"),
            ("http://[::1]:8080/api.php/provide/vod/", "http://[::1]:8080", "http://[::1]:8080/api.php/provide/vod/"),
            ("https://a.example.invalid/api.php/provide/vod", "https://a.example.invalid", "https://a.example.invalid/api.php/provide/vod/"),
            ("https://a.example.invalid/api.php/provide/vod/", "https://a.example.invalid", "https://a.example.invalid/api.php/provide/vod/"),
            ("https://a.example.invalid/api.php/provide/vod/at/json/", "https://a.example.invalid", "https://a.example.invalid/api.php/provide/vod/"),
            ("a.example.invalid/api.php/provide/vod/", "https://a.example.invalid", "https://a.example.invalid/api.php/provide/vod/"),
            ("https://a.example.invalid/sub/api.php/provide/vod/", "https://a.example.invalid/sub", "https://a.example.invalid/sub/api.php/provide/vod/"),
            ("https://a.example.invalid/api.php/provide/vod/?ac=list", "https://a.example.invalid", "https://a.example.invalid/api.php/provide/vod/"),
            // Arbitrary subpath after `/api.php/provide/vod` is NOT silently stripped to bare origin.
            ("https://a.example.invalid/api.php/provide/vod/arbitrary/path", "https://a.example.invalid/api.php/provide/vod/arbitrary/path", "https://a.example.invalid/api.php/provide/vod/arbitrary/path/api.php/provide/vod/"),
        ]
        for entry in cases {
            let url = try VodSource.validatedBaseURL(entry.input)
            #expect(url.absoluteString == entry.expectedBase, "input=\(entry.input)")
            let source = try VodSource(address: entry.input)
            #expect(source.apiEndpointURL.absoluteString == entry.expectedEndpoint, "input=\(entry.input)")
        }

        // IPv6 + port keeps brackets in displayName and addressKey (distinct from `[::1:8080]`).
        let ipv6WithPort = try VodSource(name: "", address: "http://[::1]:8080")
        #expect(ipv6WithPort.name == "[::1]:8080")
        #expect(ipv6WithPort.hostDisplay == "[::1]:8080")
        #expect(VodSource.addressKey(ipv6WithPort.baseURL) == "http://[::1]:8080")
    }

    @Test func manualDirectJSONEndpointsArePreservedAndDecodedWithTheSameRestrictions() throws {
        let host = "https://archive.example.invalid"
        for path in ["/inc/apijson.php", "/api/provide/vod/", "/provide/vod/from/publichd/at/json/"] {
            let original = try VodSource(address: host + path + "?ac=videolist&at=json")
            #expect(original.apiEndpointURL.absoluteString == host + path + "?at=json")
            #expect(original.origin == .manual && !original.publicNetworkOnly)
            let restored = try JSONDecoder().decode(VodSource.self, from: JSONEncoder().encode(original))
            #expect(restored == original)
            let request = try #require(VodCMSClient.searchURL(for: restored, query: "fixture"))
            let items = URLComponents(url: request, resolvingAgainstBaseURL: false)?.queryItems ?? []
            #expect(items.filter { $0.name == "at" }.map(\.value) == ["json"])
            #expect(items.filter { $0.name == "ac" }.map(\.value) == ["videolist"])
        }
        let marker = try VodSource(address: host + "/api.php/provide/vod/at/json/")
        #expect(marker.apiEndpointURL.path == "/api.php/provide/vod" || marker.apiEndpointURL.path == "/api.php/provide/vod/")
        #expect(marker.fixedAPIQuery == [URLQueryItem(name: "at", value: "json")])
        #expect(try JSONDecoder().decode(VodSource.self, from: JSONEncoder().encode(marker)) == marker)
        let manual = try VodSource(address: host + "/inc/apijson.php")
        var row = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(manual)) as? [String: Any])
        for bad in [host + "/unknown", "https://elsewhere.example.invalid/inc/apijson.php",
                    host + "/inc/apijson.php?token=placeholder", host + "/inc/apijson.php?at=xml",
                    host + "/inc/apijson.php?ac=delete", host + "/inc/apijson.php?custom=yes"] {
            row["importedEndpoint"] = bad
            #expect(throws: FlayerError.self) {
                _ = try JSONDecoder().decode(VodSource.self, from: JSONSerialization.data(withJSONObject: row))
            }
        }
        #expect(throws: FlayerError.self) { _ = try VodSource(address: host + "/api.php/provide/vod?custom=yes") }
    }

    @Test(arguments: [
        "",
        "   ",
        "ftp://a.example.invalid",
        "file:///etc/passwd",
        "javascript:alert(1)",
        "mailto:test@example.invalid",
        "https://user:pass@a.example.invalid",
        "https://user@a.example.invalid",
        "https://a.example.invalid#section",
        "https://a.example.invalid/api.php/provide/vod#frag",
        "https://a.example.invalid/?query=1",
        "https://a.example.invalid/api.php/provide/vod/arbitrary/path?foo=bar",
        "https://a.example.invalid:99999",
        "https://bad host.example.invalid",
        "https://.example.invalid",
        "a!b$c",
        "https://a_b.example.invalid",
        "时轨之门",
        "https://999.999.999.999",
        "https://" + String(repeating: "a", count: 64) + ".example.invalid",
    ])
    func addressValidationRejectsDisallowedInputs(_ input: String) {
        #expect(throws: FlayerError.self) {
            _ = try VodSource.validatedBaseURL(input)
        }
    }

    @Test func emptyLongAndControlCharacterNamesNormalizeAndSurvivePersistenceRoundTrip() throws {
        let bare = try VodSource(name: "   ", address: "https://a.example.invalid/api.php/provide/vod/")
        #expect(bare.name == "a.example.invalid")
        let withPort = try VodSource(name: "", address: "http://127.0.0.1:8088")
        #expect(withPort.name == "127.0.0.1:8088")

        // Interior `\n`, `\t`, NUL, and >256-byte CJK names normalize on init and survive JSON relaunch decode.
        let controlName = try VodSource(name: "示例\n源\t名称\u{0000}A", address: "https://ctrl.example.invalid")
        #expect(controlName.name == "示例 源 名称A")
        #expect(!controlName.name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains))

        let hugeCJK = String(repeating: "时", count: 120) // 360 UTF-8 bytes
        let longName = try VodSource(name: hugeCJK, address: "https://long.example.invalid")
        #expect(longName.name.utf8.count <= 256 && !longName.name.isEmpty)

        var prefs = FlayerPreferences()
        prefs.vodEnabled = true
        prefs.vodSources = [controlName, longName]
        let encoded = try JSONEncoder().encode(prefs)
        let decoded = try JSONDecoder().decode(FlayerPreferences.self, from: encoded)
        #expect(decoded.vodSources.count == 2)
        #expect(decoded.vodSources.map(\.id) == [controlName.id, longName.id])
        #expect(decoded.vodSources[0].name == "示例 源 名称A")
        #expect(decoded.vodSources[1].name == longName.name)
    }
}
