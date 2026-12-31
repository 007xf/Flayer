import AppKit
import os
import SwiftUI
import Testing
@testable import Flayer

extension DriveStubSerial {
    @Suite(.serialized) @MainActor struct OnlineSubtitle073PanelTests {
        private func state(_ client: OpenSubtitlesRESTClient) -> OnlineSubtitleState {
            let state = OnlineSubtitleState(defaults: nil, isolated: false, makeClient: { client })
            state.refreshKey()
            state.script = .all
            state.announce = { _ in }
            return state
        }

        /// Service documentation, not a measured response (evidence §1/§3); a quota response needs a top-level quota field.
        @Test func download406RequiresARecognizedFieldAndNeverRetries() async throws {
            let now = Date(timeIntervalSince1970: 1_800_000_000), reset = now.addingTimeInterval(3600)
            let client = try Osub073.service(Osub073Vault(), now: { now })
            let cases: [(String, Data, OpenSubtitlesRESTError)] = [
                ("remaining", try Osub073.json(["remaining": 0]), .quotaExceeded(nil)),
                ("reset_time", try Osub073.json(["reset_time": "01:00:00"]), .quotaExceeded(nil)),
                ("reset_time_utc", try Osub073.json(["reset_time_utc": ISO8601DateFormatter().string(from: reset)]), .quotaExceeded(reset)),
                ("empty", Data(), .http(406))
            ]
            for (label, body, expected) in cases {
                DriveStubProtocol.install(answers: [.init(status: 406, body: body)])
                await #expect(throws: expected, "\(label)") { try await client.download(Osub073.hit()) }
                #expect(DriveStubProtocol.requests.map(\.httpMethod) == ["POST"], "\(label)")
            }
        }

        @Test func unclassified406ReturnsOneVisibleFailureWithoutWritingOrAttaching() async throws {
            let client = try Osub073.service(Osub073Vault()), panel = state(client), hit = Osub073.hit()
            let media = OnlineSubtitleState.Target(url: Osub073.media, generation: 1, cacheGeneration: nil)
            await panel.search(for: media, current: { media }, using: { _, _ in [hit] }).value
            DriveStubProtocol.install(answers: [.init(status: 406, body: Data())])
            let job = try #require(panel.download(hit, current: { media }, fetchDetails: { hit, expired in
                try await client.downloadDetails(hit, onExpiry: expired)
            }, persist: { _, _ in Issue.record("must not write"); throw CancellationError() },
               attach: { _, _ in Issue.record("must not attach"); throw CancellationError() },
               didAttach: { Issue.record("must not announce a download") }))
            await job.value
            let error = OpenSubtitlesRESTError.http(406)
            #expect(panel.panelStatus == FL("下载失败：\(error.localizedDescription)"))
            #expect(panel.downloading == nil && panel.hits == [hit])
            #expect(DriveStubProtocol.requests.map(\.httpMethod) == ["POST"])
        }

        /// The responder changes the playing file after receiving the signed request and BEFORE returning a stub 401.
        /// The client, not this test, expires the bearer. Only the account is shared across different playing media.
        @Test func staleSearchAndDownloadExpireTheAccountWithoutPublishingToReplacementMedia() async throws {
            for download in [false, true] {
                let vault = Osub073Vault(token: Osub073.token), client = try Osub073.service(vault)
                let panel = state(client), hit = Osub073.hit(), otherHit = Osub073.hit(45)
                let fileA = OnlineSubtitleState.Target(url: Osub073.media, generation: 1, cacheGeneration: nil)
                let fileB = OnlineSubtitleState.Target(url: Osub073.media.deletingLastPathComponent().appendingPathComponent("雾港的回声.mkv"), generation: 2, cacheGeneration: nil) // l10n-ignore
                let changed = OSAllocatedUnfairLock(initialState: false)
                let current: @MainActor () -> OnlineSubtitleState.Target? = { changed.withLock { $0 } ? fileB : fileA }
                #expect(panel.hasToken && client.hasLoginToken)
                if download {
                    await panel.search(for: fileA, current: current, using: { _, _ in [hit] }).value
                }
                // Expiry is an existing, documented service-code path; no real account or service is used.
                DriveStubProtocol.install { request in
                    if request.value(forHTTPHeaderField: "Authorization") != nil {
                        changed.withLock { $0 = true }
                        return .init(status: 401)
                    }
                    return .init(body: Osub073.rows)
                }
                var announcements = 0
                panel.announce = { _ in announcements += 1 }
                let job: Task<Void, Never>
                if download {
                    job = try #require(panel.download(hit, current: current, fetchDetails: { hit, expired in
                        try await client.downloadDetails(hit, onExpiry: expired)
                    }, persist: { _, _ in Issue.record("stale download wrote"); throw CancellationError() },
                       attach: { _, _ in Issue.record("stale download attached"); throw CancellationError() },
                       didAttach: { Issue.record("stale download announced") }))
                } else {
                    job = panel.search(for: fileA, current: current, usingDetails: { url, codes, expired in
                        try await client.searchDetails(mediaURL: url, languages: codes, onExpiry: expired)
                    })
                }
                let currentMessage = "Current playback status"
                panel.message = currentMessage
                panel.hits = [otherHit]
                await job.value
                #expect(current() == fileB && !panel.hasToken && !client.hasLoginToken)
                #expect(vault.record.withLock { $0.values[Osub073.tokenSlot] == nil && $0.writes == [Osub073.tokenSlot] })
                #expect(panel.hits == [otherHit] && panel.message == currentMessage && announcements == 0)
                let requests = DriveStubProtocol.requests
                #expect(requests.map(\.httpMethod) == (download ? ["POST"] : ["GET", "GET"]))
                #expect(requests.map { $0.value(forHTTPHeaderField: "Authorization") != nil } == (download ? [true] : [true, false]))
            }
        }

        @Test func classicChooserKeepsTheMessageAndLinksOnlyTheDomainUnderEveryLanguage() throws {
            _ = NSApplication.shared
            for language in FlayerL10n.Language.allCases {
                try FlayerL10n.$override.withValue(language) {
                    let prompt = OpenSubtitlesRESTError.signInExpired.localizedDescription + "\n\nChoose a subtitle to download from OpenSubtitles."
                    let (alert, popup) = AppState.subtitleChooser((1...9).map { Osub073.hit($0) }, title: "时轨之门", informativeText: prompt) // l10n-ignore
                    #expect(alert.informativeText == prompt && popup.numberOfItems == 8)
                    #expect(popup.indexOfSelectedItem == 0)
                    // All labels are identical, but each provider hit must still have its own index.
                    #expect(Set(popup.itemArray.map(\.title)).count == 1)
                    popup.selectItem(at: 6)
                    #expect(popup.indexOfSelectedItem == 6)
                    #expect(alert.buttons.map(\.title) == ["Download", "Cancel"])
                    let stack = try #require(alert.accessoryView as? NSStackView)
                    #expect(stack.arrangedSubviews.count == 2 && stack.arrangedSubviews.first === popup)
                    let credit = try #require(stack.arrangedSubviews.last as? NSTextField)
                    let value = credit.attributedStringValue
                    #expect(value.string == "Subtitles provided by OpenSubtitles.com")
                    let range = (value.string as NSString).range(of: "OpenSubtitles.com")
                    var linked = NSRange()
                    #expect(value.attribute(.link, at: 0, effectiveRange: nil) == nil)
                    let url = value.attribute(.link, at: range.location, effectiveRange: &linked) as? URL
                    #expect(url?.absoluteString == "https://www.opensubtitles.com" && linked == range)
                    #expect(credit.isSelectable && credit.allowsEditingTextAttributes)
                }
            }
        }

        @Test func danmakuCandidateTransitionsAlwaysOfferOneTagForThePickerValue() {
            let a = DandanplayMatchCandidate(episodeID: 1, animeID: nil, animeTitle: "星环战记", episodeTitle: "1", type: nil, shift: 0) // l10n-ignore
            let b = DandanplayMatchCandidate(episodeID: 2, animeID: nil, animeTitle: "晴空物语", episodeTitle: "2", type: nil, shift: 0) // l10n-ignore
            let panel = DandanplayState(snapshot: .init())
            #expect(panel.searchIsPrimary)
            panel.candidates = [a, b]
            func check(_ selection: Int64?, _ ids: [Int64?]) {
                #expect(!panel.searchIsPrimary && panel.pickerSelection == selection)
                #expect(panel.pickerRows.map(\.id) == ids)
                #expect(panel.pickerRows.filter { $0.id == panel.pickerSelection }.count == 1)
            }
            check(nil, [nil, 1, 2])
            panel.pickerSelection = 2
            check(2, [1, 2])
            panel.candidates = [a] // the old selection is not a valid tag in the replacement batch
            check(nil, [nil, 1])
            panel.pickerSelection = 1
            check(1, [1])
            panel.pickerSelection = nil
            check(nil, [nil, 1])
            panel.candidates = []
            #expect(panel.searchIsPrimary)
        }

        /// Build the actual panel off screen; only its credential lookup/HTTP and disposable app data are supplied.
        /// Geometry comes from rows that actually participate in the form (not source text or a parallel mock view).
        private func hosted<V: View>(_ view: V, width: CGFloat = 500, height: CGFloat = 780) -> [String: CGRect] {
            _ = NSApplication.shared
            var frames: [String: CGRect] = [:]
            let content = view.frame(width: width, height: height)
                .coordinateSpace(name: "flayerLayoutProbe")
                .environment(\.flayerLayoutProbe, { key, box in frames[key] = box })
            let host = NSHostingView(rootView: content)
            host.frame = CGRect(x: 0, y: 0, width: width, height: height)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            _ = RunLoop.main.run(mode: .default, before: .distantPast)
            host.layoutSubtreeIfNeeded()
            return withExtendedLifetime(window) { frames }
        }

        @Test func actualPanelOpeningUsesOnlyLocalStatusAndShowsRowsForThisKeySource() throws {
            let work = try ArtworkTestSupport.scratchFolder("osub-panel-rows")
            defer { try? FileManager.default.removeItem(at: work) }
            let root = try FlayerUITestEnvironment.prepareRoot(in: work)
            let cases: [(builtIn: Bool, saved: Bool, signedIn: Bool)] = [
                (true, true, false), (true, false, true), (false, true, true), (false, false, false)
            ]
            try FlayerUITestEnvironment.$renderRoot.withValue(root) {
                try FlayerUITestEnvironment.$renderDefaults.withValue(FlayerInMemoryDefaults()) {
                    let prefs = FlayerPreferencesStore(fileURL: work.appendingPathComponent("settings.json"),
                                                      mediaServerTokens: MemoryMediaServerTokenStore())
                    try FlayerPreferencesStore.$scopedStore.withValue(prefs) {
                        let fixture = try FlayerRenderFixture(work: work)
                        defer { fixture.library.close() }
                        for c in cases {
                            DriveStubProtocol.install(answers: [])
                            let vault = Osub073Vault(key: c.saved ? Osub073.saved : nil, token: c.signedIn ? Osub073.token : nil)
                            let client = try Osub073.service(vault, builtIn: c.builtIn)
                            var lookups = 0
                            let panel = OnlineSubtitleState(defaults: nil, isolated: false, makeClient: { lookups += 1; return client })
                            if c.signedIn { panel.hits = [Osub073.hit()] }
                            let frames = hosted(FlayerOnlineSubtitlePanel(session: fixture.session, makeState: { _ in panel }))
                            #expect(lookups > 0 && panel.keyStatusLoaded && !panel.searching && panel.message == nil)
                            #expect(DriveStubProtocol.requests.isEmpty)
                            #expect(panel.hasToken == c.signedIn && panel.canSearch == (c.saved || c.builtIn))
                            #expect((frames["osub.panel.key.saved"] != nil) == (!c.builtIn && c.saved))
                            #expect((frames["osub.panel.key.input"] != nil) == (!c.builtIn && !c.saved))
                            let account = try #require(frames[c.signedIn ? "osub.panel.account.signedIn" : "osub.panel.account.signedOut"],
                                                       "account row for \(c), mounted rows: \(frames.keys.sorted())")
                            #expect(frames[c.signedIn ? "osub.panel.account.signedOut" : "osub.panel.account.signedIn"] == nil)
                            let credit = try #require(frames["osub.panel.attribution"])
                            #expect(account.height > 0 && credit.height > 0)
                            if !c.builtIn {
                                let key = try #require(frames[c.saved ? "osub.panel.key.saved" : "osub.panel.key.input"])
                                #expect(key.midY < account.midY)
                            }
                            if !c.builtIn && !c.saved {
                                #expect(panel.panelStatus == FL("先填写你自己的 OpenSubtitles API Key。"))
                            }
                            panel.downloading = "42"
                            #expect(!panel.canSearch)
                        }
                    }
                }
            }
        }

        @MainActor private final class MountedPanel {
            private final class TestWindow: NSWindow { override var canBecomeKey: Bool { true } }
            private final class Observation {
                var frames = [String: CGRect]()
                var urls = [URL]()
            }
            private final class HostingView: NSHostingView<AnyView> {
                override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
            }

            private let observation: Observation
            private let window: NSWindow
            private let host: HostingView
            var frames: [String: CGRect] { observation.frames }
            var openedURLs: [URL] { observation.urls }

            init<V: View>(_ view: V, width: CGFloat = 550, height: CGFloat = 820, acceptsClicks: Bool = false) {
                _ = NSApplication.shared
                let observation = Observation()
                self.observation = observation
                let content = view.frame(width: width, height: height)
                    .coordinateSpace(name: "flayerLayoutProbe")
                    .environment(\.flayerTextScale, 1)
                    .environment(\.colorScheme, .light)
                    .environment(\.flayerHoverOverride, false)
                    .environment(\.flayerLayoutProbe, { key, rect in observation.frames[key] = rect })
                    .environment(\.openURL, OpenURLAction { url in
                        observation.urls.append(url)
                        return .handled // never opens a browser or connects anywhere
                    })
                host = HostingView(rootView: AnyView(content))
                host.frame = CGRect(origin: .zero, size: .init(width: width, height: height))
                window = TestWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: .aqua)
                window.contentView = host
                if acceptsClicks {
                    window.setFrameOrigin(NSPoint(x: -12000, y: -12000))
                    window.orderBack(nil)
                    window.makeKey()
                }
                layout()
            }

            func close() {
                window.orderOut(nil)
                window.contentView = nil
                window.close()
            }

            private func layout() {
                host.layoutSubtreeIfNeeded()
                host.displayIfNeeded()
                _ = RunLoop.main.run(mode: .default, before: .distantPast)
                host.layoutSubtreeIfNeeded()
            }

            /// Flush queued SwiftUI updates and main-actor tasks, not a wall-clock wait.
            func settle() async {
                for _ in 0..<3 {
                    await withCheckedContinuation { (resume: CheckedContinuation<Void, Never>) in
                        DispatchQueue.main.async { resume.resume() }
                    }
                    layout()
                }
            }

            func click(_ probe: String) throws {
                let rect = try #require(frames[probe], "missing \(probe) from \(frames.keys.sorted())")
                let usable = window.isVisible && rect.width > 0 && rect.height > 0
                try #require(usable, "\(probe): rect \(rect), window visible \(window.isVisible)")
                let local = CGPoint(x: rect.midX, y: host.isFlipped ? rect.midY : host.bounds.height - rect.midY)
                try #require(host.hitTest(local) != nil, "\(probe): no hit at \(local)")
                let point = host.convert(local, to: nil)
                window.makeKey()
                let time = ProcessInfo.processInfo.systemUptime
                let down = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [],
                    timestamp: time, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                let up = try #require(NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [],
                    timestamp: time + 0.02, windowNumber: window.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 0))
                window.sendEvent(down)
                window.sendEvent(up)
            }

            /// Read the solid capsule beside the actual label. Neither artwork nor a picture file is produced.
            func pillFill(_ probe: String) throws -> [CGFloat] {
                let label = try #require(frames[probe])
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let x = Int((label.maxX + 5) * CGFloat(bitmap.pixelsWide) / host.bounds.width)
                let y = Int(label.midY * CGFloat(bitmap.pixelsHigh) / host.bounds.height)
                try #require((0..<bitmap.pixelsWide).contains(x) && (0..<bitmap.pixelsHigh).contains(y))
                let sample = try #require(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                return [sample.redComponent, sample.greenComponent, sample.blueComponent]
            }
        }

        private func installedPill(_ title: String) -> String { "flayer.pill.label." + title }
        private func notice(_ text: String) -> String { "osub.panel.notice." + text }

        private func withMountedSession(playing: Bool = false,
            _ operation: @MainActor (FlayerSession) async throws -> Void) async throws {
            let work = try ArtworkTestSupport.scratchFolder("osub-panel-mounted")
            defer { try? FileManager.default.removeItem(at: work) }
            let root = try FlayerUITestEnvironment.prepareRoot(in: work)
            try await FlayerUITestEnvironment.$renderRoot.withValue(root) {
                try await FlayerUITestEnvironment.$renderDefaults.withValue(FlayerInMemoryDefaults()) {
                    let prefs = FlayerPreferencesStore(fileURL: work.appendingPathComponent("settings.json"),
                                                      mediaServerTokens: MemoryMediaServerTokenStore())
                    try await FlayerPreferencesStore.$scopedStore.withValue(prefs) {
                        let fixture = try FlayerRenderFixture(work: work)
                        defer { fixture.library.close() }
                        fixture.session.attachedPreferences = prefs
                        fixture.coordinator.scriptedEngineOpen = { _, _ in }
                        do {
                            if playing {
                                let media = work.appendingPathComponent("时轨之门.wav") // l10n-ignore
                                try Data(SurroundFixtures.wav(channels: 1, rate: 16_000, data: [UInt8](repeating: 0, count: 3200))).write(to: media)
                                try await fixture.coordinator.open(.init(source: .url(media), autoplay: false, enginePreference: .mpv))
                            }
                            try await operation(fixture.session)
                        } catch {
                            await fixture.coordinator.shutdown()
                            throw error
                        }
                        await fixture.coordinator.shutdown()
                    }
                }
            }
        }

        @Test func mountedPanelShowsRemovalAndHintOnTwoLinesInEveryLanguage() async throws {
            try await withMountedSession { session in
                for language in FlayerL10n.Language.allCases {
                    try await FlayerL10n.$override.withValue(language) {
                        let vault = Osub073Vault(key: Osub073.saved), client = try Osub073.service(vault, builtIn: false)
                        let state = OnlineSubtitleState(defaults: nil, isolated: false, makeClient: { client })
                        DriveStubProtocol.install(answers: [])
                        let panel = MountedPanel(FlayerOnlineSubtitlePanel(session: session, makeState: { _ in state }), acceptsClicks: true)
                        defer { panel.close() }
                        await panel.settle()
                        try panel.click(installedPill(FL("移除")))
                        await panel.settle()
                        let removed = FL("已移除 API Key"), hint = FL("先填写你自己的 OpenSubtitles API Key。")
                        #expect(panel.frames[notice(removed + "\n" + hint)] != nil, "\(language.rawValue): \(panel.frames.keys.sorted())")
                        #expect(panel.frames[notice(removed + " " + hint)] == nil)
                        #expect(panel.frames["osub.panel.key.input"] != nil)
                        #expect(vault.record.withLock { $0.writes == [Osub073.keySlot] && $0.values[Osub073.keySlot] == nil })
                        #expect(DriveStubProtocol.requests.isEmpty)
                    }
                }
            }
        }

        @Test func mountedIsolatedPanelRetainsSourceGuidanceButNotBundledKeyInput() async throws {
            try await withMountedSession { session in
                for bundled in [false, true] {
                    DriveStubProtocol.install(answers: [])
                    var reads = 0
                    let stub = try Osub073.service(Osub073Vault(key: Osub073.saved))
                    let state = OnlineSubtitleState(defaults: nil, isolated: true, bundledBuild: bundled, makeClient: { reads += 1; return stub })
                    let panel = MountedPanel(FlayerOnlineSubtitlePanel(session: session, makeState: { _ in state }))
                    defer { panel.close() }
                    await panel.settle()
                    let isolatedStatus = FL("GUI 验收使用隔离数据，尚未配置真实服务凭据")
                    let hint = FL("先填写你自己的 OpenSubtitles API Key。")
                    #expect(panel.frames[notice(bundled ? isolatedStatus : isolatedStatus + "\n" + hint)] != nil)
                    #expect((panel.frames["osub.panel.key.input"] != nil) == !bundled)
                    #expect(panel.frames["osub.panel.key.saved"] == nil)
                    #expect(reads == 0 && !state.hasKey && !state.hasToken && DriveStubProtocol.requests.isEmpty)
                }
            }
        }

        @Test func mountedSearchStaysSilentUntilClickAndIsDisabledWithoutKeyOrDuringDownload() async throws {
            try await withMountedSession(playing: true) { session in
                let cases: [(built: Bool, saved: Bool, download: Bool)] = [
                    (false, false, false), (true, false, true), (true, false, false), (false, true, false)
                ]
                for c in cases {
                    let vault = Osub073Vault(key: c.saved ? Osub073.saved : nil)
                    let client = try Osub073.service(vault, builtIn: c.built)
                    let state = OnlineSubtitleState(defaults: nil, isolated: false, makeClient: { client })
                    state.script = .all
                    state.announce = { _ in }
                    state.downloading = c.download ? "42" : nil
                    DriveStubProtocol.install(answers: [.init(body: Osub073.rows)])
                    let panel = MountedPanel(FlayerOnlineSubtitlePanel(session: session, makeState: { _ in state }), acceptsClicks: true)
                    defer { panel.close() }
                    await panel.settle()
                    let searchable = state.currentTitle(session) != nil
                    let readyAndIdle = state.keyStatusLoaded && !state.searching && state.hits.isEmpty
                    let silentOnOpen = DriveStubProtocol.requests.isEmpty
                    #expect(searchable, "must have a searchable playing file")
                    #expect(readyAndIdle)
                    #expect(silentOnOpen, "a ready panel must not send a request as it mounts")
                    let mountedSearchLabel = panel.frames[installedPill(FL("搜索字幕"))] != nil
                    try #require(mountedSearchLabel, "the mounted button must be titled Search Subtitles")
                    try panel.click("osub.panel.search")
                    let work = state.searchTask
                    let shouldBeDisabled = c.download || (!c.built && !c.saved)
                    let expectedDownload: String? = c.download ? "42" : nil
                    await panel.settle()
                    if shouldBeDisabled {
                        let noSearch = work == nil && state.searchTask == nil && !state.searching && state.message == nil
                        let keptDownload = state.downloading == expectedDownload
                        let noRequests = DriveStubProtocol.requests.isEmpty
                        #expect(noSearch)
                        #expect(keptDownload)
                        #expect(noRequests)
                    } else {
                        await (work ?? state.searchTask)?.value
                        let methods = DriveStubProtocol.requests.map(\.httpMethod)
                        let ids = state.hits.map(\.id)
                        #expect(methods == ["GET"])
                        #expect(ids == ["42"])
                    }
                }
            }
        }

        @Test func mountedAttributionActivatesOnlyItsRealDomainLinkWithAndWithoutResults() async throws {
            try await withMountedSession { session in
                for hits in [[], [Osub073.hit()]] {
                    DriveStubProtocol.install(answers: [])
                    let panel = MountedPanel(FlayerOnlineSubtitlePanel(session: session, snapshot: .init(hasKey: true, hits: hits)), acceptsClicks: true)
                    defer { panel.close() }
                    await panel.settle()
                    let credit = try #require(panel.frames["osub.panel.attribution"])
                    let link = try #require(panel.frames["osub.attribution.link"])
                    #expect(credit.contains(link) && link.minX > credit.minX)
                    try panel.click("osub.attribution.link")
                    await panel.settle()
                    #expect(panel.openedURLs.map(\.absoluteString) == ["https://www.opensubtitles.com"])
                    #expect(DriveStubProtocol.requests.isEmpty)
                }
            }
        }

        @Test func mountedDanmakuPanelDeemphasizesSearchAndRemovesTheChooseOneRowAfterSelection() async throws {
            try await withMountedSession { session in
                let title = "晴空物语" // l10n-ignore
                let candidates = [1, 2].map { n in
                    DandanplayMatchCandidate(episodeID: Int64(n), animeID: nil, animeTitle: title,
                                            episodeTitle: String(n), type: nil, shift: 0)
                }
                let search = installedPill(FL("搜索")), match = installedPill(FL("按文件指纹自动匹配"))
                struct Measured {
                    let searchFill: [CGFloat]
                    let matchFill: [CGFloat]
                    let belowSearch: CGFloat?
                    var contrast: CGFloat { zip(searchFill, matchFill).map { abs($0.0 - $0.1) }.max() ?? 0 }
                }
                @MainActor func measure(_ matches: [DandanplayMatchCandidate], selected: Int64?) async throws -> Measured {
                    let panel = MountedPanel(FlayerDandanplayPanel(session: session, snapshot: .init(
                        configured: true, candidates: matches, selected: selected, query: title, episode: "1")))
                    defer { panel.close() }
                    await panel.settle()
                    let searchFrame = try #require(panel.frames[search])
                    let gap = panel.frames[installedPill(FL("加载弹幕"))].map { $0.midY - searchFrame.midY }
                    return try Measured(searchFill: panel.pillFill(search), matchFill: panel.pillFill(match), belowSearch: gap)
                }
                let empty = try await measure([], selected: nil)
                let unselected = try await measure(candidates, selected: nil)
                let selected = try await measure(candidates, selected: 2)
                let stale = try await measure(candidates, selected: 3)
                #expect(empty.contrast > 0.12 && unselected.contrast < 0.03 && selected.contrast < 0.03)
                #expect(empty.belowSearch == nil)
                let unselectedGap = try #require(unselected.belowSearch), selectedGap = try #require(selected.belowSearch)
                let staleGap = try #require(stale.belowSearch)
                #expect(unselectedGap - selectedGap > 8 && abs(staleGap - unselectedGap) < 1)
            }
        }
    }
}
