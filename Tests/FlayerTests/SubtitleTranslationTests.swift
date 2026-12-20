import Foundation
import Testing
@testable import Flayer

private actor RecordingSubtitleTranslator: SubtitleTextTranslating {
    var requests: [String] = []
    let replacement: String?
    let failAt: Int?
    init(replacement: String? = nil, failAt: Int? = nil) { self.replacement = replacement; self.failAt = failAt }
    func translate(_ text: String, sourceLanguage: String, targetLanguage: String) async throws -> String {
        requests.append(text)
        if requests.count == failAt { throw SubtitleTranslationError.invalidResponse }
        return replacement ?? "译文「\(text)」"
    }
}

private struct SlowSubtitleTranslator: SubtitleTextTranslating {
    func translate(_ text: String, sourceLanguage: String, targetLanguage: String) async throws -> String {
        try await Task.sleep(nanoseconds: 5_000_000_000)
        return "译文"
    }
}

@Suite("Style-preserving subtitle translation")
struct SubtitleTranslationTests {
    @Test func whitespaceOnlyStyleFragmentPreservesEachSpaceAndTiming() async throws {
        let srt = "1\n00:00:00,000 --> 00:00:04,000\n<i>x</i><b>y</b><u>z</u>\n"
        let t = RecordingSubtitleTranslator(replacement: "a     b")
        let r = try await SubtitleTranslationService.translate(text: srt, format: .srt, targetLanguage: "de", mode: .translatedOnly,
            options: .init(translateWholeCue: true), using: t)
        #expect(r.text == "1\n00:00:00,000 --> 00:00:04,000\n<i>a  </i><b>   </b><u>b</u>\n")
        #expect(await t.requests.count == 1)
    }

    @Test func equalSRTCuesAreWrittenOnceAndCountedWhileCaseDifferencesRemainBilingual() async throws {
        let prefix = "1\n00:00:01,000 --> 00:00:02,000\nSame\n\n2\n00:00:03,000 --> 00:00:04,000\nSame\n\n"
        let lastCue = "3\n00:00:05,000 --> 00:00:06,000\nsame"
        let result = try await SubtitleTranslationService.translate(text: prefix + lastCue + "\n", format: .srt,
            sourceLanguage: "en", targetLanguage: "fr", using: RecordingSubtitleTranslator(replacement: "  Same  "))
        #expect(result.text == prefix + lastCue + "\nSame\n")
        #expect(result.warnings == [FL("有 \(2) 句的译文与原文相同，未重复写出。")])
        #expect(result.translatedSegmentCount == 3)
    }

    @Test(arguments: [SubtitleFormat.ass, .ssa])
    func equalASSFamilyCuesRetainOriginalLayoutAndTranslatedOnlyStillUsesRequestedStyle(format: SubtitleFormat) async throws {
        let source = "[Events]\nDialogue: 0,0:00:01.00,0:00:02.00,Main,,0,0,0,,{\\b1}Same{\\b0}\n"
        let translator = RecordingSubtitleTranslator(replacement: " Same ")
        let bilingual = try await SubtitleTranslationService.translate(text: source, format: format, targetLanguage: "fr", using: translator)
        #expect(bilingual.text == source)
        #expect(bilingual.warnings == [FL("有 \(1) 句的译文与原文相同，未重复写出。")])
        let translatedOnly = try await SubtitleTranslationService.translate(text: source, format: format, targetLanguage: "fr",
            mode: .translatedOnly, options: .init(translatedScale: 0.8), using: translator)
        #expect(translatedOnly.text.contains("{\\fscx80.000"))
        #expect(translatedOnly.text.hasSuffix("{\\b1}Same{\\b0}\n"))
        #expect(translatedOnly.warnings.isEmpty)
    }

    @Test func equalWholeCueWebVTTKeepsItsOriginalMarkupAndCountsOnce() async throws {
        let source = "WEBVTT\n\nid\n00:01.000 --> 00:02.000 align:start\n<b>Hello</b> <i>world</i>\n"
        let translator = RecordingSubtitleTranslator(replacement: "Hello world")
        let result = try await SubtitleTranslationService.translate(text: source, format: .webVTT, targetLanguage: "fr",
            options: .init(translateWholeCue: true), using: translator)
        #expect(result.text == source)
        #expect(result.warnings == [FL("有 \(1) 句的译文与原文相同，未重复写出。")])
        #expect(result.translatedSegmentCount == 2)
    }

    @Test func assOnlyChangesTextAndPreservesCommaAndCRLF() async throws {
        let header = "[Script Info]\r\nTitle: Author title\r\n[V4+ Styles]\r\nFormat: Name, Fontname, Fontsize\r\nStyle: Main,Arial,24\r\n[Events]\r\nFormat: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\r\nComment: 0,0:00:00.00,0:00:01.00,Main,,0,0,0,,Do not translate this\r\n"
        let prefix = "Dialogue: 3,0:01:02.30,0:01:05.40,Main,Alice,0012,0034,0056,,"
        let source = header + prefix + "{\\an8\\pos(320,40)\\c&H00FF00&}Hello, world!\\N{\\i1} Second line {\\i0}\r\n"
        let translator = RecordingSubtitleTranslator()
        let result = try await SubtitleTranslationService.translate(text: source, format: .ass, sourceLanguage: "en", targetLanguage: "zh-Hans", mode: .translatedOnly, using: translator)
        #expect(result.text == header + prefix + "{\\an8\\pos(320,40)\\c&H00FF00&}译文「Hello, world!」\\N{\\i1} 译文「Second line」 {\\i0}\r\n")
        #expect(await translator.requests == ["Hello, world!", "Second line"])
        #expect(result.translatedSegmentCount == 2)
        #expect(result.skippedCueCount == 0)
    }

    @Test func bilingualAssResetsStyleAndRetainsOriginalAndOverrides() async throws {
        let source = "[Events]\nFormat: Layer,Start,End,Style,Name,MarginL,MarginR,MarginV,Effect,Text\nDialogue: 0,0:00:01.00,0:00:02.00,Main,,0,0,0,,{\\b1}Hello{\\b0}\n"
        let result = try await SubtitleTranslationService.translate(text: source, format: .ass, targetLanguage: "zh", using: RecordingSubtitleTranslator(replacement: "你好"))
        #expect(result.text.hasSuffix("{\\b1}Hello{\\b0}\\N{\\rMain}{\\b1}你好{\\b0}\n"))
    }

    @Test func drawingAndKaraokeRemainByteIdenticalWithWarnings() async throws {
        let source = "[Events]\nFormat: Layer,Start,End,Style,Name,MarginL,MarginR,MarginV,Effect,Text\nDialogue: 0,0:00:01.00,0:00:02.00,Main,,0,0,0,,{\\k20}Hello{\\k30} world\nDialogue: 0,0:00:01.00,0:00:02.00,Main,,0,0,0,,{\\p1}m 0 0 l 2 2{\\p0}\n"
        let translator = RecordingSubtitleTranslator()
        let result = try await SubtitleTranslationService.translate(text: source, format: .ass, targetLanguage: "zh", using: translator)
        #expect(result.text == source)
        #expect(result.skippedCueCount == 2)
        #expect(result.warnings.count == 2)
        #expect(await translator.requests.isEmpty)
    }

    @Test func vttMetadataCueSettingsAndMarkupSurvive() async throws {
        let source = "WEBVTT\r\n\r\nSTYLE\r\n::cue(.red) { color: red; }\r\n\r\nNOTE author text\r\nDo not translate\r\n\r\ncue-id\r\n00:01.000 --> 00:03.000 align:start line:10%\r\n<v Alice><c.red>Hello</c> &amp; <i>world</i>\r\nSecond line\r\n\r\n"
        let translator = RecordingSubtitleTranslator()
        let result = try await SubtitleTranslationService.translate(text: source, format: .webVTT, targetLanguage: "zh", mode: .translatedOnly, using: translator)
        #expect(result.text.contains("STYLE\r\n::cue(.red) { color: red; }\r\n\r\nNOTE author text\r\nDo not translate"))
        #expect(result.text.contains("00:01.000 --> 00:03.000 align:start line:10%\r\n<v Alice><c.red>译文「Hello」</c> &amp; <i>译文「world」</i>\r\n译文「Second line」"))
        #expect(await translator.requests == ["Hello", "world", "Second line"])
    }

    @Test func srtBilingualPreservesTimingAndMultilineMarkup() async throws {
        let source = "1\r\n00:00:01,001 --> 00:00:03,999\r\n<b>Hello</b>\r\nWorld\r\n\r\n"
        let result = try await SubtitleTranslationService.translate(text: source, format: .srt, targetLanguage: "zh", using: RecordingSubtitleTranslator())
        #expect(result.text == "1\r\n00:00:01,001 --> 00:00:03,999\r\n<b>Hello</b>\r\nWorld\r\n<b>译文「Hello」</b>\r\n译文「World」\r\n\r\n")
    }

    @Test func providerCannotInjectSubtitleStructure() async throws {
        let source = "1\n00:00:01,000 --> 00:00:03,000\nHello\n\n"
        let result = try await SubtitleTranslationService.translate(text: source, format: .srt, targetLanguage: "zh", mode: .translatedOnly, using: RecordingSubtitleTranslator(replacement: "<b>A&B</b>"))
        #expect(result.text.contains("&lt;b&gt;A&amp;B&lt;/b&gt;"))
        await #expect(throws: SubtitleTranslationError.self) {
            try await SubtitleTranslationService.translate(text: source, format: .srt, targetLanguage: "zh", using: RecordingSubtitleTranslator(replacement: "New\nCue"))
        }
        let ass = "[Events]\nDialogue: 0,0:00:01.00,0:00:02.00,Main,,0,0,0,,Hello\n"
        await #expect(throws: SubtitleTranslationError.self) {
            try await SubtitleTranslationService.translate(text: ass, format: .ass, targetLanguage: "zh", using: RecordingSubtitleTranslator(replacement: "{\\p1}"))
        }
    }

    @Test func repeatedVisibleTextUsesOneProviderRequest() async throws {
        let source = "1\n00:00:01,000 --> 00:00:03,000\nHello\n\n2\n00:00:04,000 --> 00:00:06,000\n<i>Hello</i>\n"
        let translator = RecordingSubtitleTranslator()
        let result = try await SubtitleTranslationService.translate(text: source, format: .srt, targetLanguage: "zh", using: translator)
        #expect(result.translatedSegmentCount == 2)
        #expect(await translator.requests == ["Hello"])
    }

    @Test func failingTranslationNeverCreatesPartialExport() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("source.srt")
        let output = folder.appendingPathComponent("translated.srt")
        let data = Data("1\n00:00:01,000 --> 00:00:03,000\nHello\nWorld\n".utf8)
        try data.write(to: source)
        await #expect(throws: SubtitleTranslationError.self) {
            try await SubtitleTranslationService.translateFile(source: source, destination: output, targetLanguage: "zh", using: RecordingSubtitleTranslator(failAt: 2))
        }
        #expect(!FileManager.default.fileExists(atPath: output.path))
        #expect(try Data(contentsOf: source) == data)
        let result = try await SubtitleTranslationService.translateFile(source: source, destination: output, targetLanguage: "zh", using: RecordingSubtitleTranslator())
        #expect(try String(contentsOf: output, encoding: .utf8) == result.text)
        await #expect(throws: SubtitleTranslationError.self) {
            try await SubtitleTranslationService.translateFile(source: source, destination: output, targetLanguage: "zh", using: RecordingSubtitleTranslator())
        }
        await #expect(throws: SubtitleTranslationError.self) {
            try await SubtitleTranslationService.translateFile(source: source, destination: source, targetLanguage: "zh", using: RecordingSubtitleTranslator())
        }
    }

    @Test func cancellationDoesNotExport() async throws {
        let source = "1\n00:00:01,000 --> 00:00:03,000\nHello\n"
        let task = Task {
            try Task.checkCancellation()
            return try await SubtitleTranslationService.translate(text: source, format: .srt, targetLanguage: "zh", using: SlowSubtitleTranslator())
        }
        task.cancel()
        do { _ = try await task.value; Issue.record("Cancelled job unexpectedly completed") }
        catch is CancellationError { }
    }

    @Test func unicodeBOMAndUTF16FileKeepSourceStructure() async throws {
        let ass = "\u{FEFF}[Events]\r\nDialogue: 0,0:00:01.00,0:00:02.00,Main,,0,0,0,,Hello\r\n"
        let result = try await SubtitleTranslationService.translate(text: ass, format: .ass, targetLanguage: "zh", mode: .translatedOnly, using: RecordingSubtitleTranslator(replacement: "你好"))
        #expect(result.text.hasPrefix("\u{FEFF}[Events]\r\n"))
        #expect(result.text.hasSuffix(",,你好\r\n"))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for encoding in [String.Encoding.utf16, .utf32] {
            let source = folder.appendingPathComponent("source-\(encoding.rawValue).srt")
            let output = folder.appendingPathComponent("output-\(encoding.rawValue).srt")
            let text = "1\r\n00:00:01,000 --> 00:00:03,000\r\nHello\r\n\r\n"
            let data = text.data(using: encoding)!
            try data.write(to: source)
            let result = try await SubtitleTranslationService.translateFile(source: source, destination: output, targetLanguage: "zh", mode: .translatedOnly, using: RecordingSubtitleTranslator(replacement: "你好"))
            #expect(result.text == "1\r\n00:00:01,000 --> 00:00:03,000\r\n你好\r\n\r\n")
            #expect(try Data(contentsOf: source) == data)
        }
    }

    @Test func malformedAssAndUnsupportedFormatsFailBeforeProvider() async throws {
        let translator = RecordingSubtitleTranslator()
        await #expect(throws: SubtitleTranslationError.self) {
            try await SubtitleTranslationService.translate(text: "[Events]\nFormat: Text,Style\nDialogue: Hello,Main\n", format: .ass, targetLanguage: "zh", using: translator)
        }
        await #expect(throws: SubtitleTranslationError.self) {
            try await SubtitleTranslationService.translate(text: "Text", format: .sami, targetLanguage: "zh", using: translator)
        }
        #expect(await translator.requests.isEmpty)
    }

    @Test func deepLXEndpointValidation() throws {
        for endpoint in ["https://api.example.com/translate", "http://127.0.0.1:1188/translate", "http://localhost:1188/translate"] {
            _ = try DeepLXSubtitleTranslator(configuration: .init(endpoint: URL(string: endpoint)!))
        }
        for endpoint in ["http://api.example.com/translate", "https://u:p@api.example.com/translate", "file:///tmp/translate", "https://api.example.com/translate?token=secret"] {
            #expect(throws: SubtitleTranslationError.self) {
                try DeepLXSubtitleTranslator(configuration: .init(endpoint: URL(string: endpoint)!))
            }
        }
    }
}

private struct MockTranslationCredentials: TranslationCredentialStoring {
    func token(for account: String) throws -> String? { "test-only-token" }
    func setToken(_ token: String?, for account: String) throws { }
}

private final class TranslationURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (Int, Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (status, body) = try Self.handler!(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type":"application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() { }
}

@Suite("DeepLX JSON transport", .serialized)
struct DeepLXTransportTests {
    private func provider(retries: Int = 0) throws -> DeepLXSubtitleTranslator {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TranslationURLProtocol.self]
        return try DeepLXSubtitleTranslator(configuration: .init(endpoint: URL(string: "https://translation.test/translate")!, tokenAccount: "flayer.deeplx.https://translation.test", maximumRetries: retries), credentials: MockTranslationCredentials(), session: URLSession(configuration: config))
    }

    @Test func requestAndResponseUseDeepLXSchema() async throws {
        TranslationURLProtocol.handler = { request in
            #expect(request.httpMethod == "POST")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-only-token")
            // URLSession may turn the body into an InputStream before URLProtocol sees it.
            var data = request.httpBody
            if data == nil, let stream = request.httpBodyStream {
                stream.open(); defer { stream.close() }
                var result = Data(); var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: buffer.count); if n > 0 { result.append(buffer, count: n) } else { break } }
                data = result
            }
            let body = try JSONSerialization.jsonObject(with: data ?? Data()) as! [String: String]
            #expect(body == ["text":"Hello", "source_lang":"EN", "target_lang":"ZH"])
            return (200, Data(#"{"code":200,"data":"你好"}"#.utf8))
        }
        defer { TranslationURLProtocol.handler = nil }
        #expect(try await provider().translate("Hello", sourceLanguage: "en", targetLanguage: "zh-Hans") == "你好")
    }

    @Test func httpErrorsAreTypedAndDoNotExposeBodyOrToken() async throws {
        TranslationURLProtocol.handler = { _ in (429, Data("secret response body".utf8)) }
        defer { TranslationURLProtocol.handler = nil }
        do {
            _ = try await provider().translate("Hello", sourceLanguage: "en", targetLanguage: "zh")
            Issue.record("Expected HTTP error")
        } catch let error as SubtitleTranslationError {
            #expect(error.localizedDescription.contains("429"))
            #expect(!error.localizedDescription.contains("secret"))
            #expect(!error.localizedDescription.contains("token"))
        }
    }

    @Test func longTextIsSplitWithinAnonymousUTF16Limit() async throws {
        var calls: [String] = []
        TranslationURLProtocol.handler = { request in
            var data = request.httpBody
            if data == nil, let stream = request.httpBodyStream {
                stream.open(); defer { stream.close() }
                var result = Data(); var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: buffer.count); if n > 0 { result.append(buffer, count: n) } else { break } }
                data = result
            }
            let body = try JSONSerialization.jsonObject(with: data ?? Data()) as! [String: String]
            calls.append(body["text"]!)
            return (200, try JSONSerialization.data(withJSONObject: ["code":200,"data":body["text"]!]))
        }
        defer { TranslationURLProtocol.handler = nil }
        let text = Array(repeating: "Hello😀", count: 450).joined(separator: " ")
        let translated = try await provider().translate(text, sourceLanguage: "en", targetLanguage: "zh")
        #expect(translated == text)
        #expect(calls.count > 1)
        #expect(calls.allSatisfy { $0.utf16.count <= 1400 })
    }

    @Test func boundedResponseRejectsOversizedJSON() async throws {
        TranslationURLProtocol.handler = { _ in (200, Data(repeating: 65, count: 1024 * 1024 + 1)) }
        defer { TranslationURLProtocol.handler = nil }
        await #expect(throws: SubtitleTranslationError.self) {
            try await provider().translate("Hello", sourceLanguage: "en", targetLanguage: "zh")
        }
    }

    @Test func transientRateLimitRetriesThenSucceeds() async throws {
        var calls = 0
        TranslationURLProtocol.handler = { _ in
            calls += 1
            return calls == 1 ? (429, Data()) : (200, Data(#"{"code":200,"data":"你好"}"#.utf8))
        }
        defer { TranslationURLProtocol.handler = nil }
        #expect(try await provider(retries: 1).translate("Hello", sourceLanguage: "en", targetLanguage: "zh") == "你好")
        #expect(calls == 2)
    }

    @Test func languageRegionUnderscoreUsesAPIHyphen() async throws {
        TranslationURLProtocol.handler = { request in
            var data = request.httpBody
            if data == nil, let stream = request.httpBodyStream {
                stream.open(); defer { stream.close() }
                var result = Data(); var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: buffer.count); if n > 0 { result.append(buffer, count: n) } else { break } }
                data = result
            }
            let body = try JSONSerialization.jsonObject(with: data ?? Data()) as! [String: String]
            #expect(body["source_lang"] == "EN-US")
            #expect(body["target_lang"] == "PT-BR")
            return (200, Data(#"{"code":200,"data":"Olá"}"#.utf8))
        }
        defer { TranslationURLProtocol.handler = nil }
        #expect(try await provider().translate("Hello", sourceLanguage: "en_US", targetLanguage: "pt_BR") == "Olá")
    }

    @Test func serviceAndMalformedResponseFail() async throws {
        for body in [#"{"code":500,"message":"failure"}"#, #"{"code":200,"data":""}"#, #"{"data":"missing code"}"#, "not JSON"] {
            TranslationURLProtocol.handler = { _ in (200, Data(body.utf8)) }
            await #expect(throws: SubtitleTranslationError.self) {
                try await provider().translate("Hello", sourceLanguage: "en", targetLanguage: "zh")
            }
        }
        TranslationURLProtocol.handler = nil
    }
}
