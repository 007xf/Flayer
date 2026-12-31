import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Flayer

/// Volume glyph, poster-tile alignment, the sign-in window's loading state, the Info tab's headings and the 检查器 menu item.
@Suite("Small fixes, batch 1", .serialized)
@MainActor struct FlayerSmallFixesBatch1Tests {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    // MARK: Volume glyph

    @Test func theVolumeGlyphIsOneSpeakerWhoseLitWavesFollowTheVolume() {
        #expect(FlayerVolumeGlyph.symbol(volume: 0.5, isMuted: false) == "speaker.wave.3.fill")
        #expect(FlayerVolumeGlyph.variableValue(volume: 0.5, isMuted: false) == 0.5)
        #expect(FlayerVolumeGlyph.variableValue(volume: 0.2, isMuted: false) == 0.2)
        #expect(FlayerVolumeGlyph.variableValue(volume: 1, isMuted: false) == 1)
        #expect(FlayerVolumeGlyph.variableValue(volume: 1.6, isMuted: false) == 1, "above 100 % counts as 1")
        #expect(FlayerVolumeGlyph.variableValue(volume: 2, isMuted: false) == 1)
    }

    @Test func aMutedOrSilentVolumeIsTheSlashedSpeakerWithNoVariableValue() {
        #expect(FlayerVolumeGlyph.symbol(volume: 0.7, isMuted: true) == "speaker.slash.fill")
        #expect(FlayerVolumeGlyph.variableValue(volume: 0.7, isMuted: true) == nil)
        #expect(FlayerVolumeGlyph.symbol(volume: 0, isMuted: false) == "speaker.slash.fill")
        #expect(FlayerVolumeGlyph.variableValue(volume: 0, isMuted: false) == nil)
    }

    @Test func theVolumeOSDCarriesTheSameSymbolAndValueAsTheButton() {
        let ui = FlayerUIState()
        ui.showOSD("音量", symbol: FlayerVolumeGlyph.waves, level: 0.4, symbolValue: 0.8)
        #expect(ui.osd?.symbol == "speaker.wave.3.fill" && ui.osd?.symbolValue == 0.8)
    }

    // MARK: Poster tile

    @Test func posterTileCentresItsTitle() throws {
        let tile = try String(contentsOf: Self.root.appendingPathComponent("Sources/Flayer/Flayer/DesignSystem/FlayerSurfaceComponents.swift"), encoding: .utf8)
        let start = try #require(tile.range(of: "struct FlayerPosterTile"))
        let end = try #require(tile.range(of: "private var poster: some View", range: start.upperBound..<tile.endIndex))
        let body = String(tile[start.lowerBound..<end.lowerBound])
        #expect(!body.contains("var textAlignment:"), "callers cannot set the title or caption alignment")
        #expect(body.contains("VStack(alignment: .center, spacing: FlayerMetrics.posterTextGap)")
            && body.contains("VStack(alignment: .center, spacing: FlayerMetrics.posterCaptionGap)"))
        #expect(body.contains(".multilineTextAlignment(.center)")
            && body.contains(".frame(maxWidth: .infinity, alignment: .center)"))
        #expect(!body.contains("alignment: .leading"), "no leading rule is left in the caption block")
        let flayerRoot = Self.root.appendingPathComponent("Sources/Flayer/Flayer")
        let enumerator = try #require(FileManager.default.enumerator(at: flayerRoot, includingPropertiesForKeys: nil))
        var leadingCallers: [String] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let source = try String(contentsOf: url, encoding: .utf8)
            if source.contains("textAlignment: .leading") {
                leadingCallers.append(url.path.replacingOccurrences(of: flayerRoot.path + "/", with: ""))
            }
        }
        #expect(leadingCallers.isEmpty, "no drive, chart or other grid can opt into leading poster text: \(leadingCallers)")
    }

    @Test func posterTileRendersTitleCentred() throws {
        func titleFrame() throws -> (tileWidth: CGFloat, frame: CGRect) {
            final class Box: @unchecked Sendable { var frame: CGRect? }
            let box = Box()
            let width: CGFloat = 180
            let tile = FlayerPosterTile(title: "时轨之门", action: {}) // l10n-ignore
                .frame(width: width)
                .environment(\.flayerReportPosterFrames, true)
                .onPreferenceChange(FlayerPosterTitleFrameKey.self) { dict in
                    if let rect = dict["时轨之门"] { box.frame = rect } // l10n-ignore
                }
                .flayerTextScaleRoot()
                .flayerHostedRoot()
            let host = NSHostingView(rootView: tile)
            host.frame = NSRect(x: 0, y: 0, width: width, height: max(host.fittingSize.height, 300))
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host
            for _ in 0..<4 {
                host.layoutSubtreeIfNeeded()
                _ = RunLoop.main.run(mode: .default, before: .distantPast)
            }
            return (width, try #require(box.frame))
        }
        let centred = try titleFrame()
        #expect(abs(centred.frame.midX - centred.tileWidth / 2) <= 2, "default poster tile title should be centred (midX \(centred.frame.midX) in \(centred.tileWidth))")
    }

    // MARK: Sign-in window loading state

    private func model() -> LoginWindowModel { LoginWindowModel(platform: LoginPlatforms.platform("douyu")!) }

    @Test func theAddressRowSaysOpeningWithTheTargetHostUntilThePageCommits() {
        let m = model()
        #expect(m.address == .none && !m.showsProgress)
        m.beginLoading(host: "passport.douyu.com")
        #expect(m.address == .opening(host: "passport.douyu.com") && m.showsProgress && m.progress == 0)
        m.updateProgress(0.4)
        #expect(m.progress == 0.4)
        m.showAddress(URL(string: "https://passport.douyu.com/login"))
        #expect(m.address == .page(host: "passport.douyu.com"))
        m.updateProgress(7)
        #expect(m.progress == 1, "clamped to 0...1")
        m.syncLoading(false)
        #expect(!m.showsProgress && m.progress == 1, "the bar leaves full once the load ends")
    }

    @Test func theBarOnlyMovesForwardWithinALoadAndAnewLoadIsAFreshBar() {
        let m = model()
        m.beginLoading(host: "passport.douyu.com")
        let first = m.navigationGeneration
        m.updateProgress(0.6)
        m.updateProgress(0.3)
        #expect(m.progress == 0.6, "a lower estimate never moves the bar back")
        m.syncLoading(false)
        #expect(m.progress == 1)
        m.beginLoading(host: "passport.douyu.com")
        #expect(m.progress == 0 && m.navigationGeneration == first + 1, "the next navigation resets under a new bar identity")
        m.updateProgress(1)
        m.beginLoading()
        #expect(m.navigationGeneration == first + 2 && m.progress == 0, "a redirect that starts while loading restarts the bar too")
    }

    @Test func theFirstFrameOfARefusedGoogleAddressIsThePanel() {
        let m = LoginWindowModel(platform: LoginPlatforms.platform("youtube")!)
        #expect(!m.allowsMainFrame(m.platform.loginURL))
        #expect(m.notice == .googleSignIn && !m.isLoading, "set synchronously, before any sign-in state is read")
        #expect(m.address == .refused(host: "accounts.google.com"))
    }

    @Test func aFailedFirstPageNamesTheHostThatFailed() {
        let m = model()
        m.beginLoading(host: "passport.douyu.com")
        m.loadFailed(NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut))
        #expect(m.address == .failed(host: "passport.douyu.com"))
        #expect(m.addressAccessibilityLabel.hasSuffix("passport.douyu.com"))
    }

    @Test func aPlugInHandledLoadIsNotAFailure() {
        #expect(LoginWindowModel.failureMessage(for: NSError(domain: "WebKitErrorDomain", code: 204)) == nil)
    }

    @Test func reloadRetriesTheFailedAddressNotTheOldPage() {
        let old = URL(string: "https://passport.douyu.com/login")!, failed = URL(string: "https://passport.douyu.com/next")!
        let fallback = URL(string: "https://passport.douyu.com/")!
        let afterFailedLink = FlayerLoginWindowController.reloadPlan(failedBeforeCommit: true, currentURL: old, lastRequested: failed, fallback: fallback)
        #expect(afterFailedLink.url == failed && afterFailedLink.loadsAddress)
        let committedPageFailed = FlayerLoginWindowController.reloadPlan(failedBeforeCommit: false, currentURL: old, lastRequested: failed, fallback: fallback)
        #expect(committedPageFailed.url == old && !committedPageFailed.loadsAddress, "the page on screen is reloaded")
        let neverCommitted = FlayerLoginWindowController.reloadPlan(failedBeforeCommit: false, currentURL: nil, lastRequested: nil, fallback: fallback)
        #expect(neverCommitted.url == fallback && neverCommitted.loadsAddress)
    }

    @Test func theGooglePanelButtonOpensTheBrowserSignInOption() {
        let session = FlayerSession(controller: PlaybackCoordinator(
            configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-b1-" + UUID().uuidString + ".json")),
            library: MediaLibrary(databaseURL: FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-b1-" + UUID().uuidString + ".sqlite"))))
        let original = FlayerLoginWindowController.settingsOpener
        defer { FlayerLoginWindowController.settingsOpener = original }
        var asked: (FlayerSettingsPage, FlayerSettingsFocus?)?
        FlayerLoginWindowController.settingsOpener = { page, focus, _ in asked = (page, focus) }
        FlayerLoginWindowController.requestAccountsSettings(session: session)
        #expect(asked?.0 == .accounts && asked?.1 == .browserSignIn)
    }

    @Test func aNavigationAllowedByTheRuleSetsTheTargetHost() {
        let m = model()
        #expect(m.allowsMainFrame(URL(string: "https://passport.douyu.com/")!))
        #expect(m.targetHost == "passport.douyu.com")
    }

    @Test func aFailureShowsItsReasonAndAStartedNavigationClearsIt() {
        let m = model()
        m.beginLoading(host: "passport.douyu.com")
        m.loadFailed(NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet,
                             userInfo: [NSLocalizedDescriptionKey: "The Internet connection appears to be offline."]))
        #expect(m.failure == "The Internet connection appears to be offline." && !m.showsProgress && m.address == .failed(host: "passport.douyu.com"))
        m.syncLoading(true)
        #expect(m.failure != nil && !m.isLoading, "a stale isLoading event does not hide the failure")
        m.beginLoading()
        #expect(m.failure == nil && m.showsProgress)
    }

    @Test func aCancelledOrInterruptedNavigationIsNotAFailure() {
        let m = model()
        m.beginLoading(host: "passport.douyu.com")
        m.loadFailed(NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled))
        m.loadFailed(NSError(domain: "WebKitErrorDomain", code: 102))
        #expect(m.failure == nil && m.isLoading)
    }

    @Test func aPageThatMakesNoProgressIsNotTreatedAsAFailure() {
        let m = model()
        m.beginLoading(host: "passport.douyu.com")
        // Nothing arrives, however long: only an error sets a failure.
        #expect(m.failure == nil && m.showsProgress && m.progress == 0)
    }

    @Test func aTerminatedWebProcessIsAFailureThatCanBeReloaded() {
        let m = model()
        m.beginLoading(host: "passport.douyu.com")
        m.contentProcessEnded()
        #expect(m.failure != nil && !m.isLoading)
    }

    // MARK: Info tab headings

    private func media(audioOnly: Bool = false, video: Bool, audio: Bool) -> FlayerMediaInfo {
        FlayerMediaInfo(title: "t", isAudioOnly: audioOnly, container: "mkv",
                        videoCodec: video ? "h264" : nil, width: video ? 1920 : nil, height: video ? 1080 : nil,
                        audioCodec: audio ? "aac" : nil, audioChannels: audio ? 2 : nil, audioSampleRate: audio ? 48_000 : nil,
                        engine: .mpv, renderer: "gpu")
    }

    @Test func aHeadingWithNothingUnderItIsNotDrawn() {
        let silent = media(video: true, audio: false)
        #expect(!InfoTab.videoRows(silent).isEmpty && InfoTab.audioRows(silent).isEmpty)
        let music = media(audioOnly: true, video: false, audio: true)
        #expect(InfoTab.videoRows(music).isEmpty && !InfoTab.audioRows(music).isEmpty)
        let both = media(video: true, audio: true)
        #expect(InfoTab.audioRows(both).map(\.label) == [FL("编码"), FL("声道"), FL("采样率")])
        #expect(InfoTab.videoRows(both).first?.label == FL("编码"))
    }

    // MARK: 显示 > 检查器

    @Test func theInspectorItemNeedsMediaOutsideMiniMode() {
        #expect(FlayerMenuBuilder.inspectorItemEnabled(hasMedia: true, isMiniMode: false))
        #expect(!FlayerMenuBuilder.inspectorItemEnabled(hasMedia: false, isMiniMode: false), "home screen: nothing to show")
        #expect(!FlayerMenuBuilder.inspectorItemEnabled(hasMedia: true, isMiniMode: true), "mini mode does not draw the inspector")
    }

    @Test func theMenuItemIsValidatedAgainstTheSession() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-batch1-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let coordinator = PlaybackCoordinator(
            configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        let session = FlayerSession(controller: coordinator)
        let builder = FlayerMenuBuilder(session: session)
        let view = try #require(builder.mainMenu(registeringIn: nil).items.compactMap(\.submenu).first { $0.title == FL("显示") })
        let item = try #require(view.items.first { $0.title == FL("检查器") })
        #expect(!builder.validateMenuItem(item), "no media: disabled")
        session.model.phase = .playing
        session.model.media = FlayerMediaInfo(title: "t", engine: .mpv, renderer: "gpu")
        #expect(builder.validateMenuItem(item))
        session.ui.isMiniMode = true
        #expect(!builder.validateMenuItem(item))
    }
}
