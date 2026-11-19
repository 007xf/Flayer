import AppKit
import Foundation
import Testing
@testable import Flayer

/// A failed open clears model.media, so the home page shows; these check that the
/// error and a working retry still reach it, and that error text is readable.
@Suite("Open failures stay visible and recoverable")
@MainActor struct FlayerErrorPresentationTests {
    @Test func failedOpenKeepsItsErrorAndRequestForTheHomePage() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-error-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        let session = FlayerSession(controller: c)
        let missing = folder.appendingPathComponent("不存在.mp4")
        let request = FlayerOpenRequest(source: .url(missing), autoplay: false)
        await #expect(throws: FlayerError.self) { try await c.open(request) }
        #expect(c.model.media == nil && !session.hasMedia, "The home page is what shows after a failed open")
        let failure = try #require(session.openFailure)
        #expect(failure.category == .fileNotFound)
        #expect(failure.recoveries.contains(.retry))
        guard case .url(let retried)? = c.lastOpenRequest?.source else { Issue.record("No request kept for retry"); return }
        #expect(retried == missing, "Retry must not depend on model.media, which a failed open clears")
        c.close()
        #expect(session.openFailure == nil, "Closing dismisses the card")
        await c.shutdown(); c.library.close()
    }

    @Test func unplayableMediaKeepsMpvsReasonAsDetail() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-error-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        let garbage = folder.appendingPathComponent("broken.mkv")
        try Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 7919) }).write(to: garbage)
        do {
            try await c.open(.init(source: .url(garbage), autoplay: true, enginePreference: .mpv))
            Issue.record("Random bytes must not open")
        } catch let error as FlayerError {
            #expect(error.category == .decoderFailure)
            let detail = try #require(error.detail, "mpv's reason is kept for 复制详情")
            #expect(detail.hasPrefix("libmpv："))
            #expect(!detail.contains(folder.path), "No local path in the detail")
        }
        await c.shutdown(); c.library.close()
    }

    @Test func loginRequiredRoomsOfferTheBuiltInBrowserLogin() throws {
        let page = try #require(URL(string: "https://live.bilibili.com/1"))
        let raw = NativeLiveError(.liveLoginRequired, "该直播间需要登录").flayerError
        let mapped = PlaybackCoordinator.openFailure(raw, request: .init(source: .url(page)))
        #expect(mapped.recoveries.first == .openLiveBrowserLogin(page))
        #expect(mapped.recoveries.contains(.retry))
        let typed = PlaybackCoordinator.openFailure(raw, request: .init(source: .text(" https://live.bilibili.com/1 ")))
        #expect(typed.recoveries.first == .openLiveBrowserLogin(page))
        let other = FlayerError(category: .network, message: "网络错误", recoveries: [.retry])
        #expect(PlaybackCoordinator.openFailure(other, request: .init(source: .url(page))) == other)
    }

    @Test func uiOptionsSurviveMissingAndUnreadableFields() throws {
        var saved = FlayerUIOptions()
        saved.osdMessages = false; saved.playlistStyle = 4; saved.windowOpacity = 0.8
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any])
        object.removeValue(forKey: "quickSearchLargeItems")      // written by an older version
        object["topmost"] = "某个以后才有的模式"                   // value an older version cannot read
        let decoded = try JSONDecoder().decode(FlayerUIOptions.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(!decoded.osdMessages && decoded.playlistStyle == 4 && decoded.windowOpacity == 0.8, "Other options keep their saved values")
        #expect(decoded.quickSearchLargeItems == FlayerUIOptions().quickSearchLargeItems)
        #expect(decoded.topmost == FlayerUIOptions().topmost)
        #expect(try JSONDecoder().decode(FlayerUIOptions.self, from: JSONEncoder().encode(saved)) == saved)
    }

    @Test func errorsDescribeThemselvesInReadableChinese() {
        let error: Error = FlayerError(category: .network, message: "直播画质与线路切换需要 mpv 内核", detail: "detail")
        #expect(error.localizedDescription == "直播画质与线路切换需要 mpv 内核")
        #expect((error as? FlayerError)?.copyableReport.contains("类别：network") == true)
        let capture: [CaptureError] = [.noCurrentItem, .noVideoTrack, .noAudioTrack, .unsupportedFormat("x"), .cannotCreateWriter("x"),
            .writerFailed("x"), .readerFailed("x"), .pixelBufferUnavailable, .imageConversionFailed, .screenCaptureDenied,
            .screenCaptureUnavailable("x"), .microphoneDenied, .recordingInProgress, .notRecording, .outputDirectoryUnavailable("x")]
        for item in capture {
            let text = item.localizedDescription
            #expect(text.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }, "\(item) still reads as English")
        }
        #expect(CaptureError.screenCaptureDenied.localizedDescription.contains("系统设置"))
    }
}
