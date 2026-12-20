import Foundation
import Testing
@testable import Flayer

@Suite("Ad rules: validation, summaries and availability")
struct VodHLSRulesSheetTests {
    typealias Rules = VodHLSRulesRules

    @Test func originIsNormalised() {
        #expect(Rules.origin("cdn.example.com")?.absoluteString == "https://cdn.example.com")
        #expect(Rules.origin("  HTTP://CDN.EXAMPLE.COM:8080/ \n")?.absoluteString == "http://cdn.example.com:8080")
        for value in ["", "file:///a", "ftp://cdn.example.com", "https://cdn.example.com/folder",
                      "https://user@cdn.example.com", "https://cdn.example.com?x", "https://cdn.example.com#x",
                      "https://cdn.example.com:70000"] {
            #expect(Rules.origin(value) == nil)
        }
    }

    @Test func validationOrder() throws {
        let origin = try #require(Rules.origin("cdn.example.com"))
        let first = try VodHLSRules(authorizedOrigin: origin, honorTimedCuePairs: true)
        let full = Array(repeating: first, count: 64)
        let many = (1...257).map { "/ad/\($0).ts" }.joined(separator: "\n")
        let same = "https://CDN.example.com:443"
        #expect(Rules.validate(address: same, cue: false, paths: "  ", existing: full) == .failure(.empty))
        #expect(Rules.validate(address: same, cue: true, paths: many, existing: full) == .failure(.limit))
        #expect(Rules.validate(address: same, cue: true, paths: many, existing: [first]) == .failure(.paths))
        #expect(Rules.validate(address: same, cue: true, paths: "bad", existing: [first]) == .failure(.duplicate))
        for path in ["no-slash", "//first", "/a?key", "/a#fragment"] {
            #expect(Rules.validate(address: same, cue: false, paths: path, existing: []) == .failure(.invalid))
        }
        let valid = try Rules.validate(address: same, cue: false, paths: "/ad/1.ts", existing: []).get()
        #expect(!valid.honorTimedCuePairs)
        #expect(valid.exactAdSegmentCount == 1)
        #expect(Rules.host(valid) == "cdn.example.com")
        let other = try Rules.validate(address: "cdn.example.com:8443", cue: true, paths: "", existing: [first]).get()
        #expect(Rules.host(other) == "cdn.example.com:8443")
    }

    @Test func pathsAreSplitTrimmedAndDeduplicated() {
        let text = " \n /ad/first.ts \r\n  /ad/next.ts  \n /ad/first.ts\n"
        #expect(Rules.paths(text) == Set(["/ad/first.ts", "/ad/next.ts"]))
        #expect(Rules.paths("  \n   ").isEmpty)
    }

    @Test func summaryFollowsCountAndA1() {
        #expect(Rules.summary(count: nil) == FL("无法读取广告规则"))
        #expect(Rules.summary(count: 0) == FL("自动识别"))
        #expect(Rules.summary(count: 1) == FL("自动识别，另有 \(1) 条来源规则"))
        #expect(Rules.summary(count: 2) == FL("自动识别，另有 \(2) 条来源规则"))
    }

    @Test func deletingRemovesOnlyThatRule() throws {
        let a = try VodHLSRules(authorizedOrigin: #require(Rules.origin("cdn-a.example.com")), honorTimedCuePairs: true)
        let b = try VodHLSRules(authorizedOrigin: #require(Rules.origin("cdn-b.example.com")), honorTimedCuePairs: true)
        var saved = [a, b]
        var calls = 0
        let result = Rules.remove(a, from: saved) { saved = $0; calls += 1 }
        #expect(result == [b])
        #expect(saved == [b])
        _ = Rules.remove(a, from: saved) { saved = $0; calls += 1 }
        #expect(calls == 1)
        #expect(throws: VodPlayerError.storageUnavailable) {
            _ = try Rules.remove(b, from: saved) { _ in throw VodPlayerError.storageUnavailable }
        }
        #expect(saved == [b])
    }

    @Test func theSheetClosesWhenTheFeatureIsTurnedOff() {
        var p = FlayerPreferences()
        for master in [false, true] {
            for enabled in [false, true] {
                p.vodEnabled = master
                p.setVodOptIn(.hlsEdits, to: enabled)
                #expect(Rules.shouldClose(p) == !(master && enabled))
            }
        }
    }
}
