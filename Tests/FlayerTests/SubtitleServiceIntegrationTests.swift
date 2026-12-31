import Foundation
import Testing
@testable import Flayer

private final class SubtitleRESTFixtureProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (Int, Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            guard let handler = Self.handler else { throw OpenSubtitlesRESTError.invalidResponse }
            let (code, body) = try handler(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body); client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() { }
}
private struct RESTCredentials: TranslationCredentialStoring {
    let missing: Bool
    init(missing: Bool = false) { self.missing = missing }
    func token(for account: String) throws -> String? { missing ? nil : (account.contains("apiKey") ? "fixture-api-key" : "fixture-login-token") }
    func setToken(_ token: String?, for account: String) throws { }
}

@Suite("Current OpenSubtitles REST API", .serialized)
struct OpenSubtitlesRESTTests {
    @Test func releaseFileNamesBecomeTitleQueries() {
        func q(_ name: String) -> String? { OpenSubtitlesRESTClient.titleQuery(for: URL(fileURLWithPath: "/tmp/" + name)) }
        #expect(q("The.Matrix.1999.1080p.BluRay.x264-GROUP.mkv") == "The Matrix 1999")
        #expect(q("[SubsPlease] Frieren.S01E05.1080p.mkv") == "Frieren S01E05")
        #expect(q("Some_Show_s02e10_720p.mp4") == "Some Show S02E10")
        #expect(q("家庭录像（2024）.mp4") == "家庭录像（2024）")
        #expect(q("x.mp4") == nil)
    }

    @Test func perFileSearchAndDownloadNeverSendKeysToSignedLink() async throws {
        let media = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(repeating: 7, count: 150000).write(to: media)
        defer { try? FileManager.default.removeItem(at: media) }
        var paths: [String] = []
        SubtitleRESTFixtureProtocol.handler = { request in
            paths.append(request.url!.path)
            if request.url!.path.hasSuffix("/subtitles") {
                #expect(request.value(forHTTPHeaderField: "Api-Key") == "fixture-api-key")
                #expect(request.url!.query!.contains("moviehash="))
                #expect(request.url!.query!.contains("query="), "A title query backs up the fingerprint")
                return (200, Data(#"{"data":[{"id":"wrong-top-level-id","attributes":{"language":"en","release":"Fixture","ratings":9,"download_count":123,"moviehash_match":true,"files":[{"file_id":42,"file_name":"../../fixture.ass"}]}}]}"#.utf8))
            }
            if request.url!.path.hasSuffix("/download") {
                #expect(request.httpMethod == "POST")
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-login-token")
                let data = try Self.body(request)
                let json = try JSONSerialization.jsonObject(with: data) as! [String: Int]
                #expect(json["file_id"] == 42)
                return (200, Data(#"{"link":"https://dl.opensubtitles.com/file.ass?token=signed-secret"}"#.utf8))
            }
            #expect(request.value(forHTTPHeaderField: "Api-Key") == nil)
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            return (200, Data("[Events]\nDialogue: 0,0:00:00.00,0:00:01.00,Default,,0,0,0,,Fixture".utf8))
        }
        defer { SubtitleRESTFixtureProtocol.handler = nil }
        let client = try makeClient()
        let hits = try await client.search(mediaURL: media)
        #expect(hits.count == 1)
        #expect(hits.first?.downloadID == "42")
        #expect(hits.first?.fileName == "fixture.ass")
        #expect(String(decoding: try await client.download(hits[0]), as: UTF8.self).contains("Fixture"))
        #expect(paths == ["/api/v1/subtitles", "/api/v1/download", "/file.ass"])
    }
    @Test func missingKeyUnsafeLinkAndUnclassified406AreActionableWithoutBodyLeak() async throws {
        let hit = OnlineSubtitleHit(id: "1", language: "en", fileName: "f.srt", release: "f", rating: 0, downloads: 0, format: "srt", downloadID: "1")
        await #expect(throws: OpenSubtitlesRESTError.self) { try await makeClient(missing: true).download(hit) }
        SubtitleRESTFixtureProtocol.handler = { _ in (200, Data(#"{"link":"https://not-subtitles.example/f.srt?secret=token"}"#.utf8)) }
        defer { SubtitleRESTFixtureProtocol.handler = nil }
        await #expect(throws: OpenSubtitlesRESTError.self) { try await makeClient().download(hit) }
        SubtitleRESTFixtureProtocol.handler = { _ in (406, Data("sensitive user response".utf8)) }
        do { _ = try await makeClient().download(hit); Issue.record("Expected unclassified HTTP 406") }
        catch {
            #expect((error as? OpenSubtitlesRESTError) == .http(406))
            #expect(error.localizedDescription == OpenSubtitlesRESTError.http(406).localizedDescription)
            #expect(!error.localizedDescription.contains("sensitive"))
        }
    }
    @Test func chineseSearchExpandsFiltersAndExcludesWrongScriptReplies() async throws {
        let media = FileManager.default.temporaryDirectory.appendingPathComponent("Test.Title." + UUID().uuidString + ".mkv")
        try Data(repeating: 5, count: 131_072).write(to: media)
        defer { try? FileManager.default.removeItem(at: media); SubtitleRESTFixtureProtocol.handler = nil }
        var filters: [String] = []
        SubtitleRESTFixtureProtocol.handler = { request in
            let url = try #require(request.url)
            #expect(url.path == "/api/v1/subtitles")
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            filters.append(items.first { $0.name == "languages" }?.value ?? "")
            let rows: [[String: Any]] = [
                ["language": "en", "ratings": 10, "files": [["file_id": 10, "file_name": "english.srt"]]],
                ["language": "zh-CN", "ratings": 7, "files": [["file_id": 11, "file_name": "simplified.ass"]]],
                ["language": "zh-tw", "ratings": 8, "files": [["file_id": 12, "file_name": "traditional.srt"]]],
                ["language": "unspecified/region", "files": [["file_id": 13, "file_name": "unknown.srt"]]]
            ]
            return (200, try JSONSerialization.data(withJSONObject: ["data": rows.map { ["attributes": $0] }]))
        }
        let client = try makeClient()
        let both = try await client.search(mediaURL: media, languages: ["zh", "zh-Hant", "zh-CN"])
        #expect(both.map(\.downloadID) == ["12", "11"])
        let traditional = try await client.search(mediaURL: media, languages: ["zh-Hant"])
        #expect(traditional.map(\.downloadID) == ["12"])
        let simplified = try await client.search(mediaURL: media, languages: ["ZH_hans", "zh-cn"])
        #expect(simplified.map(\.downloadID) == ["11"])
        let all = try await client.search(mediaURL: media, languages: [])
        #expect(all.map(\.downloadID) == ["10", "12", "11"])
        #expect(filters == ["zh-cn,zh-tw", "zh-tw", "zh-cn", ""])
    }

    @Test func cancelledAndInvalidSearchStopBeforeInspectingTheFile() async throws {
        let absent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let client = try makeClient()
        let job = Task { () async throws -> [OnlineSubtitleHit] in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await client.search(mediaURL: absent, languages: ["zh"])
        }
        await #expect(throws: CancellationError.self) { _ = try await job.value }
        await #expect(throws: OpenSubtitlesRESTError.self) {
            _ = try await client.search(mediaURL: absent, languages: ["zh", "not,a,code"])
        }
    }

    @Test func classicChinesePreferenceDoesNotChangeOtherInterfaces() {
        #expect(SubtitleOnlineService.classicSearchLanguages(interfaceLanguage: "zh-Hans") == ["zh"])
        #expect(SubtitleOnlineService.classicSearchLanguages(interfaceLanguage: "zh_Hant_TW") == ["zh"])
        #expect(SubtitleOnlineService.classicSearchLanguages(interfaceLanguage: "en") == [])
    }

    @Test func newClassicSettingsRequireOptInButPreserveSavedOptIn() throws {
        #expect(!SubtitleSettings().onlineSearchEnabled)
        var existing = SubtitleSettings()
        existing.onlineSearchEnabled = true
        let saved = try JSONEncoder().encode(existing)
        #expect(try JSONDecoder().decode(SubtitleSettings.self, from: saved).onlineSearchEnabled)
    }

    private func makeClient(missing: Bool = false) throws -> OpenSubtitlesRESTClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SubtitleRESTFixtureProtocol.self]
        return try OpenSubtitlesRESTClient(credentials: RESTCredentials(missing: missing), session: URLSession(configuration: config))
    }
    private static func body(_ request: URLRequest) throws -> Data {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open(); defer { stream.close() }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: buffer.count); guard n > 0 else { break }; data.append(buffer, count: n) }
        return data
    }
}

@Suite("Embedded subtitle extraction")
struct EmbeddedSubtitleExporterTests {
    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/ffmpeg")))
    func realAssTrackExportKeepsStylesAndSource() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-export-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let ass = folder.appendingPathComponent("01 source.ass")
        let source = #"""
        [Script Info]
        ScriptType: v4.00+
        PlayResX: 320
        PlayResY: 180
        [V4+ Styles]
        Format: Name,Fontname,Fontsize,PrimaryColour,SecondaryColour,OutlineColour,BackColour,Bold,Italic,Underline,StrikeOut,ScaleX,ScaleY,Spacing,Angle,BorderStyle,Outline,Shadow,Alignment,MarginL,MarginR,MarginV,Encoding
        Style: Main,Arial,32,&H0000FF00,&H0000FF00,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,1,0,2,10,10,10,1
        [Events]
        Format: Layer,Start,End,Style,Name,MarginL,MarginR,MarginV,Effect,Text
        Dialogue: 0,0:00:00.00,0:00:01.00,Main,,0,0,0,,{\pos(160,90)\c&H00FF00&}Hello
        """#
        try source.write(to: ass, atomically: true, encoding: .utf8)
        let movie = folder.appendingPathComponent("02 movie.mkv")
        let result = try await BackendProcess.run(executable: URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg"), arguments: ["-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i", "color=black:s=320x180:d=1", "-i", ass.path, "-map", "0:v", "-map", "1:s", "-c:v", "libx264", "-c:s", "copy", movie.path])
        #expect(result.status == 0)
        let original = try Data(contentsOf: movie)
        let exporter = try EmbeddedSubtitleExporter(temporaryDirectory: folder.appendingPathComponent("03 Exports"))
        let exported = try await exporter.export(mediaURL: movie, streamIndex: 1, codec: "ass")
        let text = try String(contentsOf: exported, encoding: .utf8)
        #expect(text.contains("Style: Main,Arial,32"))
        #expect(text.contains(#"{\pos(160,90)\c&H00FF00&}Hello"#))
        #expect(try Data(contentsOf: movie) == original)
        await #expect(throws: FlayerError.self) { try await exporter.export(mediaURL: movie, streamIndex: 1, codec: "hdmv_pgs_subtitle") }
        try await exporter.clearTemporaryExports()
        #expect(!FileManager.default.fileExists(atPath: exported.path))
    }
}

@Suite("Optional whisper.cpp runtime")
struct WhisperCLITranscriberTests {
    @Test func missingModelAndRemoteInputFailExplicitly() async throws {
        let transcriber = WhisperCLITranscriber(modelURL: URL(fileURLWithPath: "/no-such-model.bin"))
        #expect(!transcriber.isAvailable)
        await #expect(throws: AITranscriberError.self) {
            try await transcriber.transcribe(mediaURL: URL(fileURLWithPath: "/no-file.wav"), language: "en", progress: nil)
        }
        await #expect(throws: AITranscriberError.self) {
            try await transcriber.transcribe(mediaURL: URL(string: "https://example.invalid/media.mp4?token=private")!, language: "en", progress: nil)
        }
    }
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FLAYER_WHISPER_MODEL"] != nil && ProcessInfo.processInfo.environment["FLAYER_WHISPER_AUDIO"] != nil))
    func realWhisperTranscribesSynthesizedSpeech() async throws {
        let env = ProcessInfo.processInfo.environment
        let model = URL(fileURLWithPath: env["FLAYER_WHISPER_MODEL"]!)
        let media = URL(fileURLWithPath: env["FLAYER_WHISPER_AUDIO"]!)
        let transcriber = WhisperCLITranscriber(modelURL: model)
        #expect(transcriber.isAvailable)
        let start = Date()
        let cues = try await transcriber.transcribe(mediaURL: media, language: "en", progress: nil)
        let text = cues.map(\.text).joined(separator: " ").lowercased()
        #expect(!cues.isEmpty)
        #expect(text.contains("native media player"))
        #expect(text.contains("subtitle translation test"))
        #expect(cues.allSatisfy { $0.end > $0.start && $0.start >= 0 })
        if let path = env["FLAYER_WHISPER_RESULT"] {
            let summary: [String: Any] = ["passed": true, "cueCount": cues.count,
                "recognizedExpectedPhrases": true, "elapsedSeconds": Date().timeIntervalSince(start),
                "reportedBackend": transcriber.lastRuntimeBackend]
            try JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: path), options: .atomic)
        }
    }
}
