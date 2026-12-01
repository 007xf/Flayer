import Foundation
import Testing
@testable import Flayer

struct OpenAICompatibleServerReasonTests {
    @Test func extractsErrorFieldsFromTolerantJSONEnvelopes() {
        func fields(_ text: String) -> (code: String?, type: String?, message: String?) {
            OpenAICompatibleServerReason.fields(in: Data(text.utf8))
        }
        let nested = fields(#"{"error":{"message":"Invalid payload","code":42,"type":"input"},"message":"Fallback"}"#)
        #expect(nested.message == "Invalid payload")
        #expect(nested.code == "42")
        #expect(nested.type == "input")
        let topLevel = fields(#"{"error":{"message":false,"code":"input_failure"},"message":"Fallback"}"#)
        #expect(topLevel.message == "Fallback")
        #expect(topLevel.code == "input_failure")
        #expect(fields(#"{"error":"An explanation","code":true}"#).message == "An explanation")
        #expect(fields(#"{"error":"An explanation","code":true}"#).code == nil)
        #expect(fields(#"{"error":{"message":" "},"message":"Fallback"}"#).message == "Fallback")
        #expect(fields("<html>gateway error</html>").message == nil)
        #expect(fields(#"{"error":{"message":["unsupported"]}}"#).message == nil)
    }

    @Test func removesFormattingControlsAndBoundsTheReasonToOneLine() {
        let normal = OpenAICompatibleServerReason.sanitize("Gateway\0\u{1B}\u{202E}\u{200B} rejected\r\n\tthat field?", key: nil)
        #expect(normal == "Gateway rejected that field?")
        let repeated = String(repeating: "That field has an invalid value. ", count: 10)
        let clipped = OpenAICompatibleServerReason.sanitize(repeated, key: nil)
        #expect(clipped?.unicodeScalars.count == 160)
        #expect(clipped?.hasPrefix("That field has an invalid value. ") == true)
        #expect(clipped?.hasSuffix("…") == true)
        let combining = "Field" + String(repeating: "\u{0301}", count: 400)
        #expect(OpenAICompatibleServerReason.sanitize(combining, key: nil)?.unicodeScalars.count == 160)
    }

    @Test func suppressesTheFullStoredKeyAndEveryDistinctiveFragment() {
        let standIn = ["sample", "q7Z", "dummy"].joined(separator: "-")
        let fullEcho = OpenAICompatibleServerReason.sanitize("Gateway rejected \(standIn)", key: standIn) == nil
        #expect(fullEcho)
        let characters = Array(standIn)
        for offset in 0...(characters.count - 4) {
            let fragment = String(characters[offset..<(offset + 4)]).uppercased()
            let split = fragment.map(String.init).joined(separator: "\u{200B}\n")
            let fragmentHidden = OpenAICompatibleServerReason.sanitize("Gateway rejected \(split)", key: standIn) == nil
            #expect(fragmentHidden, "fragment at offset \(offset)")
        }
        let shortStandIn = "x7"
        let shortHidden = OpenAICompatibleServerReason.sanitize("Gateway rejected \(shortStandIn)", key: shortStandIn) == nil
        #expect(shortHidden)
        #expect(OpenAICompatibleServerReason.sanitize("Gateway rejected the payload.", key: standIn) == "Gateway rejected the payload.")
    }

    @Test func ordinaryWordsThatOverlapAWellKnownKeyPrefixAreNotSuppressed() {
        let fakeKey = "sk-proj-" + "Zq8xFakeStandInValue"
        let project = "The project is not allowed to use this pro model."
        #expect(OpenAICompatibleServerReason.sanitize(project, key: fakeKey) == project)
        let echoed = OpenAICompatibleServerReason.sanitize("Gateway rejected \(fakeKey)", key: fakeKey) == nil
        #expect(echoed)
        let fragment = OpenAICompatibleServerReason.sanitize("Gateway rejected \(fakeKey.suffix(6))", key: fakeKey) == nil
        #expect(fragment)
    }

    @Test func detectsPercentEscapedKeyEchoesBeforeTruncation() {
        let standIn = ["made-up", "sample"].joined(separator: "-")
        let escaped = standIn.utf8.map { String(format: "%%%02X", $0) }.joined()
        let report = String(repeating: "Fault ", count: 26) + escaped
        let keyFragment = OpenAICompatibleServerReason.keyEchoDetector(for: standIn)(report)
        let suppressed = OpenAICompatibleServerReason.sanitize(report, key: standIn) == nil
        #expect(keyFragment)
        #expect(suppressed)
    }

    @Test func redactsOpaqueCredentialsURLsAndHeaderValues() {
        let standIn = "placeholder"
        let hex = String(repeating: "a9", count: 9)
        let base64 = String(repeating: "Gh7/", count: 7) + "=="
        let relative = "/gateway?signature=\(standIn)"
        let url = "https://example:\(standIn)@service.test/v1?key=\(standIn)"
        let quotedSecretTail = "test-only-tail"
        let samples = [
            ("Bearer", "bEArer \(standIn)"),
            ("authorization", "\"Authorization\": \"Basic \(standIn)\""),
            ("prefixed credential", "sk-\(standIn)"),
            ("password", "password=\"\(standIn)\\\"\(quotedSecretTail)\""),
            ("cookie", "Cookie: session=\(standIn); another=value"),
            ("hex", hex),
            ("base64", base64),
            ("URL", url),
            ("relative URL", relative),
        ]

        for (kind, snippet) in samples {
            let reason = OpenAICompatibleServerReason.sanitize("Gateway rejected \(snippet)", key: nil)
            let didRedact = reason?.hasPrefix("Gateway rejected ") == true && reason?.contains("…") == true
                && reason?.contains(standIn) == false && reason?.contains(hex) == false && reason?.contains(base64) == false
                && reason?.contains("signature=") == false && reason?.contains("another=") == false
                && reason?.contains(quotedSecretTail) == false
            #expect(didRedact, "redaction for \(kind)")
        }
    }

    @Test func omitsTheReasonWhenNothingInformativeSurvives() {
        let blank = OpenAICompatibleServerReason.sanitize("\t\n\u{202E}", key: nil)
        #expect(blank == nil)
        let opaque = String(repeating: "a7", count: 20)
        let nothingRemains = OpenAICompatibleServerReason.sanitize("[\(opaque)]", key: nil) == nil
        #expect(nothingRemains)
    }
}
