import AppKit
import SwiftUI
import Testing
@testable import Flayer

extension DriveStubSerial {
    @Suite(.serialized) @MainActor struct OnlineSubtitle073SettingsTests {
        @MainActor private final class Reads {
            var token: [Bool] = []
            var key = 0
            var writes = 0
            func login(_ client: OpenSubtitlesRESTClient, acceptsFixtureSignIn: Bool = false) -> OnlineSubtitleLoginServices {
                .init(signIn: { _, _ in
                          if acceptsFixtureSignIn { try client.saveLoginToken(Osub073.token) }
                          else { Issue.record("Presentation must not sign in") }
                      },
                      signOut: { Issue.record("Presentation must not sign out") },
                      hasToken: { [self] in let state = client.hasLoginToken; token.append(state); return state })
            }
            func keys(_ client: OpenSubtitlesRESTClient) -> OnlineSubtitleSettingsKeyServices {
                .init(status: { [self] in key += 1; return client.keyStatus },
                      save: { [self] in writes += 1; try client.saveAPIKey($0) })
            }
        }

        /// The form of the page in a private test window. Only interaction tests order it in, behind and off screen.
        @MainActor private final class Hosted {
            private final class TestWindow: NSWindow { override var canBecomeKey: Bool { true } }
            @MainActor final class Frames: ObservableObject {
                var values: [String: CGRect] = [:]
                @Published var inset: CGFloat = 0
            }
            private struct Root<Content: View>: View {
                @ObservedObject var frames: Frames
                let content: Content
                var body: some View {
                    content.settingsPageForm(width: 580).padding(.top, frames.inset).frame(width: 580, height: 760)
                        .transaction { $0.animation = nil; $0.disablesAnimations = true }
                        .coordinateSpace(name: "flayerLayoutProbe")
                        .environment(\.flayerLayoutProbe) { name, rect in frames.values[name] = rect }
                        .flayerTextScaleRoot().flayerHostedRoot()
                }
            }
            let frames: Frames
            let host: NSHostingView<AnyView>
            let window: NSWindow
            init<V: View>(_ view: V) {
                _ = NSApplication.shared
                let frames = Frames()
                self.frames = frames
                host = NSHostingView(rootView: AnyView(Root(frames: frames, content: view)))
                let rect = NSRect(x: 0, y: 0, width: 580, height: 760)
                host.frame = rect
                window = TestWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
            }
            func startInteraction() async {
                window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
                window.orderBack(nil)
                window.makeKey()
                await settle()
            }
            func finishInteraction() {
                window.orderOut(nil)
                window.contentView = nil
                window.close()
            }
            private func center(of id: String, trailingAction: Bool = false) throws -> NSPoint {
                let rect = try #require(frames.values[id], "No mounted control for \(id)")
                try #require(rect.width > 0 && rect.height > 0)
                // A fitting action row also mounts a hidden, intrinsic-width copy of its child controls.
                // In this wide form the visible row's button sits against the trailing edge, not in that copy.
                let x = trailingAction ? rect.maxX - 16 : rect.midX
                return NSPoint(x: x, y: host.isFlipped ? rect.midY : host.bounds.height - rect.midY)
            }
            func click(_ id: String, trailingAction: Bool = false) async throws {
                let point = try center(of: id, trailingAction: trailingAction)
                try #require(host.hitTest(point) != nil, "\(id) missed hitTest")
                let location = host.convert(point, to: nil), now = ProcessInfo.processInfo.systemUptime
                window.makeKey()
                let down = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: location, modifierFlags: [],
                    timestamp: now, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                let up = try #require(NSEvent.mouseEvent(with: .leftMouseUp, location: location, modifierFlags: [],
                    timestamp: now + 0.02, windowNumber: window.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 0))
                window.sendEvent(down)
                window.sendEvent(up)
                await settle()
            }
            func fill(_ id: String, _ value: String) async throws {
                let point = try center(of: id)
                func editableField(in view: NSView) -> NSTextField? {
                    guard !view.isHidden else { return nil }
                    if let field = view as? NSTextField, field.isEditable, field.isEnabled,
                       field.bounds.contains(field.convert(point, from: host)) { return field }
                    return view.subviews.lazy.compactMap { editableField(in: $0) }.first
                }
                let field = try #require(editableField(in: host), "No native editable field at \(id)")
                window.makeKey()
                field.selectText(nil)
                let editor = try #require(field.currentEditor() as? NSTextView, "\(id) did not focus its field editor")
                editor.insertText(value, replacementRange: NSRange(location: NSNotFound, length: 0))
                await settle()
            }
            func signInFixture() async throws {
                try await fill("osub.settings.usernameInput", "fixture")
                try await fill("osub.settings.passwordInput", String(repeating: "T6", count: 8))
                try await click("osub.settings.signIn")
                try #require(displayed("osub.settings.signedIn"))
                try #require(displayed("osub.settings.login.status:\(FL("登录令牌已保存到钥匙串"))"))
            }
            /// A small offset causes still-mounted controls to report their geometry afresh. A missing probe then
            /// proves a row disappeared rather than merely stayed at the same position.
            func remeasure() async {
                // Let the Form replace the departing rows before collecting the fresh probe set.
                await settle()
                frames.values.removeAll()
                frames.inset += 8
                await settle()
            }
            func displayed(_ id: String) -> Bool {
                guard let r = frames.values[id] else { return false }
                return r.width > 0 && r.height > 0
            }
            func settle() async {
                for _ in 0..<3 {
                    host.layoutSubtreeIfNeeded()
                    await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
                }
                host.layoutSubtreeIfNeeded()
            }
        }

        @Test func settingsRowsUseTheActualSourceAndNeverOfferAnEditorForTheBundledKey() async throws {
            let vault = Osub073Vault(), client = try Osub073.service(vault)
            for (source, saved) in [(MetadataKeyOrigin.builtIn, false), (.builtIn, true), (.saved, true)] {
                let reads = Reads(), center = NotificationCenter()
                let snapshot = OnlineSubtitleLoginSnapshot(hasKey: true, hasToken: true, keySource: source, hasSavedKey: saved)
                let sheet = OnlineSubtitleSettingsSection(snapshot: snapshot, services: reads.login(client),
                    keyServices: reads.keys(client), isolated: true, windowNotifications: center)
                let hosted = Hosted(Form { sheet })
                defer { hosted.window.contentView = nil }
                await hosted.settle()
                center.post(name: NSWindow.didBecomeKeyNotification, object: hosted.window)
                await hosted.settle()
                #expect(hosted.displayed("osub.settings.keyInput") == (source != .builtIn))
                #expect(hosted.displayed("osub.settings.oldKeyRemove") == (source == .builtIn && saved))
                #expect(hosted.displayed("osub.settings.signedIn"))
                #expect(hosted.displayed("osub.settings.attribution"))
                #expect(reads.key == 0 && reads.token.isEmpty && reads.writes == 0)
            }
            #expect(vault.record.withLock { $0.probes.isEmpty && $0.reads.isEmpty && $0.writes.isEmpty })
        }

        @Test func bundledLegacyRemovalDeletesOnlyTheUnusedKeyOnceAndDisappears() throws {
            let vault = Osub073Vault(key: Osub073.saved, token: Osub073.token)
            let client = try Osub073.service(vault), reads = Reads()
            let model = OnlineSubtitleSettingsKeys(services: reads.keys(client), snapshot: nil, isolated: false, bundledBuild: true)
            model.refresh()
            #expect(model.status == .init(source: .builtIn, hasSavedKey: true))
            let remove = try #require(model.removeOldKey) // exactly the closure passed to the legacy row's button
            remove()
            #expect(model.status == .init(source: .builtIn, hasSavedKey: false))
            #expect(model.removeOldKey == nil && model.notice == FL("已移除 API Key"))
            remove()  // a stale second activation must not wipe the same slot again
            #expect(reads.writes == 1)
            #expect(vault.record.withLock { $0.writes == [Osub073.keySlot] && $0.values[Osub073.keySlot] == nil && $0.values[Osub073.tokenSlot] != nil })
            // Failure source: OpenSubtitlesRESTClient.writeCredential translates a rejected setToken into credentialUnavailable.
            let denied = Osub073Vault(key: Osub073.saved, refuseDelete: true)
            let rejected = try Osub073.service(denied)
            let failing = OnlineSubtitleSettingsKeys(services: Reads().keys(rejected), snapshot: nil, isolated: false, bundledBuild: true)
            failing.refresh()
            let attempt = try #require(failing.removeOldKey); attempt()
            #expect(failing.status.hasSavedKey && failing.removeOldKey != nil)
            #expect(failing.notice == FL("保存失败：\(OpenSubtitlesRESTError.credentialUnavailable.localizedDescription)"))
        }

        @Test func sourceBuildKeepsItsSaveAndRemoveActionsAndHandlesNoKey() throws {
            let vault = Osub073Vault(), client = try Osub073.service(vault, builtIn: false), reads = Reads()
            let model = OnlineSubtitleSettingsKeys(services: reads.keys(client), snapshot: nil, isolated: false, bundledBuild: false)
            model.refresh()
            #expect(model.status == .init(source: nil, hasSavedKey: false) && model.removeOldKey == nil)
            model.draft = Osub073.saved
            model.save(model.draft)
            #expect(model.draft.isEmpty && model.status == .init(source: .saved, hasSavedKey: true))
            model.save(nil)
            #expect(model.status == .init(source: nil, hasSavedKey: false) && reads.writes == 2)
            #expect(vault.record.withLock { $0.writes == [Osub073.keySlot, Osub073.keySlot] && $0.reads.isEmpty })
        }

        @Test func isolatedSectionNeverReadsOnAppearanceOrKeyWindowAndHidesOnlyBundledPlaceholder() async throws {
            let vault = Osub073Vault(key: Osub073.saved, token: Osub073.token), client = try Osub073.service(vault)
            for bundled in [false, true] {
                let reads = Reads(), center = NotificationCenter()
                let section = OnlineSubtitleSettingsSection(services: reads.login(client), keyServices: reads.keys(client),
                    isolated: true, bundledSubtitleKey: bundled, windowNotifications: center)
                let h = Hosted(Form { section })
                defer { h.window.contentView = nil }
                await h.settle()
                center.post(name: NSWindow.didBecomeKeyNotification, object: h.window)
                await h.settle()
                #expect(h.displayed("osub.settings.keyPlaceholder") == !bundled)
                #expect(h.displayed("osub.settings.accountPlaceholder") && h.displayed("osub.settings.attribution"))
                #expect(!h.displayed("osub.settings.keyInput") && !h.displayed("osub.settings.oldKeyRemove"))
                #expect(reads.key == 0 && reads.token.isEmpty && reads.writes == 0)
            }
            #expect(vault.record.withLock { $0.probes.isEmpty && $0.reads.isEmpty && $0.writes.isEmpty })
        }

        @Test func keyWindowRefreshesTheAlreadyOpenFormAfterTheClientClassifiesAnExpiredSignIn() async throws {
            let vault = Osub073Vault(key: Osub073.saved), client = try Osub073.service(vault)
            let center = NotificationCenter(), reads = Reads()
            // Documented service response, not measured at the service. All requests are trapped by DriveStubProtocol.
            DriveStubProtocol.install(answers: [.init(status: 401), .init(body: Osub073.empty)])
            let sheet = OnlineSubtitleSettingsSection(services: reads.login(client, acceptsFixtureSignIn: true), keyServices: reads.keys(client),
                isolated: false, bundledSubtitleKey: true, windowNotifications: center)
            let h = Hosted(Form { sheet })
            defer { h.finishInteraction() }
            await h.startInteraction()
            #expect(DriveStubProtocol.requests.isEmpty, "Opening settings must make no request")
            try #require(reads.key > 0 && h.displayed("osub.settings.oldKeyRemove"), "The mounted form must read actual saved-key presence")
            try await h.signInFixture()
            try #require(h.displayed("osub.settings.signedIn") && reads.token.last == true)
            let response = try await client.searchDetails(mediaURL: Osub073.media, languages: ["en"])
            try #require(response.signInExpired && !client.hasLoginToken && DriveStubProtocol.requests.count == 2)
            let previous = reads.token.count, previousKeys = reads.key
            center.post(name: NSWindow.didBecomeKeyNotification, object: h.window)
            await h.remeasure()
            #expect(reads.token.count == previous + 1 && reads.token.last == false)
            #expect(reads.key == previousKeys + 1, "Window-key notification must refresh key presence as well as login")
            #expect(h.displayed("osub.settings.signedOut"), "the actual signed-out row must now be in the still-mounted form")
            #expect(h.displayed("osub.settings.attribution"), "Remeasurement must show a mounted neighbour")
            let staleNoteIsVisible = h.displayed("osub.settings.login.status:\(FL("登录令牌已保存到钥匙串"))")
            #expect(!staleNoteIsVisible, "The new signed-out layout must not carry the old saved-token message")
            #expect(DriveStubProtocol.requests.count == 2, "Reactivating the window only reads local state")
        }

        @Test func actualBundledLegacyRemoveButtonDeletesOnlyTheOldKey() async throws {
            let vault = Osub073Vault(key: Osub073.saved, token: Osub073.token)
            let client = try Osub073.service(vault), reads = Reads()
            let section = OnlineSubtitleSettingsSection(services: reads.login(client), keyServices: reads.keys(client),
                isolated: false, bundledSubtitleKey: true, windowNotifications: NotificationCenter())
            let h = Hosted(Form { section })
            defer { h.finishInteraction() }
            await h.startInteraction()
            try #require(h.displayed("osub.settings.oldKeyRemove"))
            try await h.click("osub.settings.oldKeyRemove", trailingAction: true)
            await h.remeasure()
            let legacyRowIsVisible = h.displayed("osub.settings.oldKeyRemove")
            #expect(!legacyRowIsVisible, "Successful deletion must remove the visible legacy row")
            #expect(reads.writes == 1)
            #expect(vault.record.withLock { $0.writes == [Osub073.keySlot] && $0.values[Osub073.keySlot] == nil && $0.values[Osub073.tokenSlot] != nil })
            #expect(h.displayed("osub.settings.key.status:\(FL("已移除 API Key"))"))
        }

        @Test func actualLegacyRemovalFailureHasItsOwnWarningEvenWithSuccessfulSignInNote() async throws {
            // Existing client writeCredential (OpenSubtitlesRESTClient.swift:246–249) maps a storage refusal.
            let vault = Osub073Vault(key: Osub073.saved, refuseDelete: true)
            let client = try Osub073.service(vault), reads = Reads()
            let section = OnlineSubtitleSettingsSection(services: reads.login(client, acceptsFixtureSignIn: true), keyServices: reads.keys(client),
                isolated: false, bundledSubtitleKey: true, windowNotifications: NotificationCenter())
            let h = Hosted(Form { section })
            defer { h.finishInteraction() }
            await h.startInteraction()
            try await h.signInFixture()
            try await h.click("osub.settings.oldKeyRemove", trailingAction: true)
            await h.remeasure()
            #expect(vault.record.withLock { $0.writes == [Osub073.tokenSlot, Osub073.keySlot] && $0.values[Osub073.keySlot] != nil })
            #expect(h.displayed("osub.settings.oldKeyRemove"))
            let keyWarning = h.displayed("osub.settings.key.warning:\(FL("保存失败：\(OpenSubtitlesRESTError.credentialUnavailable.localizedDescription)"))")
            let loginStatus = h.displayed("osub.settings.login.status:\(FL("登录令牌已保存到钥匙串"))")
            #expect(keyWarning)
            #expect(loginStatus)
        }

        @Test func actualSourceSaveAndRemoveButtonsWriteTheTypedFixtureKey() async throws {
            let vault = Osub073Vault(), client = try Osub073.service(vault, builtIn: false), reads = Reads()
            let section = OnlineSubtitleSettingsSection(services: reads.login(client), keyServices: reads.keys(client),
                isolated: false, bundledSubtitleKey: false, windowNotifications: NotificationCenter())
            let h = Hosted(Form { section })
            defer { h.finishInteraction() }
            await h.startInteraction()
            let fixture = Osub073.saved
            try await h.fill("osub.settings.keyInput", fixture)
            try await h.click("osub.settings.keySave")
            #expect(vault.record.withLock { $0.writes == [Osub073.keySlot] && $0.values[Osub073.keySlot] == fixture })
            #expect(h.displayed("osub.settings.key.status:\(FL("API Key 已保存到钥匙串"))"))
            try await h.click("osub.settings.keyRemove")
            await h.remeasure()
            #expect(!h.displayed("osub.settings.keyRemove"))
            #expect(vault.record.withLock { $0.writes == [Osub073.keySlot, Osub073.keySlot] && $0.values[Osub073.keySlot] == nil && $0.reads.isEmpty })
            #expect(h.displayed("osub.settings.key.status:\(FL("已移除 API Key"))"))
        }

        @Test func keyWindowClearsTheKeyMessageOnceTheSavedKeyChangedButKeepsAWarning() async throws {
            let vault = Osub073Vault(), client = try Osub073.service(vault, builtIn: false), reads = Reads()
            let center = NotificationCenter()
            let section = OnlineSubtitleSettingsSection(services: reads.login(client), keyServices: reads.keys(client),
                isolated: false, bundledSubtitleKey: false, windowNotifications: center)
            let h = Hosted(Form { section })
            defer { h.finishInteraction() }
            await h.startInteraction()
            let saved = "osub.settings.key.status:\(FL("API Key 已保存到钥匙串"))"
            let removed = "osub.settings.key.status:\(FL("已移除 API Key"))"
            func becomeKey() async {
                center.post(name: NSWindow.didBecomeKeyNotification, object: h.window)
                await h.remeasure()
            }

            try await h.fill("osub.settings.keyInput", Osub073.saved)
            try await h.click("osub.settings.keySave")
            await h.remeasure()
            #expect(h.displayed(saved))
            try client.saveAPIKey(nil)  // as the panel does: not through this section
            await becomeKey()
            #expect(h.displayed("osub.settings.keyState:\(FL("未设置"))"))
            let staleNoteIsVisible = h.displayed(saved)
            #expect(!staleNoteIsVisible, "The row says not set, so the saved message must be gone")

            try await h.fill("osub.settings.keyInput", Osub073.saved)
            try await h.click("osub.settings.keySave")
            try await h.click("osub.settings.keyRemove")
            await becomeKey()  // nothing changed since the removal
            #expect(h.displayed(removed))

            // Existing client writeCredential (OpenSubtitlesRESTClient.swift) maps a storage refusal.
            let denied = Osub073Vault(key: Osub073.saved, refuseDelete: true)
            let rejected = try Osub073.service(denied, builtIn: false)
            let other = OnlineSubtitleSettingsSection(services: reads.login(rejected), keyServices: reads.keys(rejected),
                isolated: false, bundledSubtitleKey: false, windowNotifications: center)
            let r = Hosted(Form { other })
            defer { r.finishInteraction() }
            await r.startInteraction()
            try await r.click("osub.settings.keyRemove")
            let warning = "osub.settings.key.warning:\(FL("保存失败：\(OpenSubtitlesRESTError.credentialUnavailable.localizedDescription)"))"
            try #require(r.displayed(warning))
            denied.record.withLock { $0.values[Osub073.keySlot] = nil }  // lost from outside
            center.post(name: NSWindow.didBecomeKeyNotification, object: r.window)
            await r.remeasure()
            #expect(r.displayed("osub.settings.keyState:\(FL("未设置"))"))
            #expect(r.displayed(warning))
        }

        @Test func extensionsUsesTheSourceOnlyNoteButOffersThePanelInBothBuilds() async throws {
            let dir = try ArtworkTestSupport.scratchFolder("osub-extensions")
            defer { try? FileManager.default.removeItem(at: dir) }
            let coordinator = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                playlist: PlaylistStore(fileURL: dir.appendingPathComponent("playlist.json")),
                library: MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite")))
            let session = FlayerSession(controller: coordinator), folder = dir.appendingPathComponent("Models")
            let list = WhisperModelListModel(folder: folder, discovery: WhisperModelDiscovery(modelFolder: folder, roots: [folder]), listFiles: { _ in [] })
            for bundled in [false, true] {
                let h = Hosted(ExtensionsSettingsPane(session: session, whisperModels: list, bundledSubtitleKey: bundled))
                await h.settle()
                #expect(h.displayed("osub.extensions.search"))
                #expect(h.displayed("osub.extensions.searchTitle:\(FL("搜索在线字幕"))"))
                #expect(h.displayed("osub.extensions.sourceNote") == !bundled)
                h.window.contentView = nil
            }
            await coordinator.shutdown()
            coordinator.library.close()
        }

        @Test func revisedJapaneseAndBrazilianCopyUsesTheTermsOfTheShippedUI() {
            let tokenNote: FlayerText = "登录后，Flayer 只在钥匙串里保存 OpenSubtitles 签发的登录令牌，不保存密码。令牌用于按账号计算下载额度，可以不登录；令牌过期后会提示重新登录。"
            let searchNote: FlayerText = "本地文件按文件指纹和文件名搜索，指纹匹配的结果排在前面；网盘和在线影视只按片名搜索。在播放器的“字幕 › 在线字幕”面板中选择语言并下载。"
            FlayerL10n.$override.withValue(.ja) {
                #expect(FL("未登录（可选）") == "未サインイン（任意）")
                let text = FL(tokenNote)
                #expect(["サインインすると", "サインインは任意", "サインイン中のダウンロード", "再サインイン"].allSatisfy(text.contains))
            }
            FlayerL10n.$override.withValue(.ptBR) {
                #expect(FL("搜索在线字幕") == "Buscar Legendas Online")
                #expect(FL(searchNote).contains("Legendas › Legendas Online"))
                #expect(FL(tokenNote).contains("no Chaveiro"))
            }
        }

        @Test func sidebarFindsOnlineSubtitlesWithEitherSpelling() {
            var scope = FlayerSettingsSearchScope(FlayerPreferences())
            for sync in [false, true] {
                scope.subtitleSync = sync
                for query in ["OpenSubtitles", "字幕", "API Key"] {
                    let hits = FlayerSettingsPage.matching(query, scope: scope)
                    #expect(hits.contains(.pane(.subtitles)) && hits.contains(.pane(.extensions)),
                        "\(query) must find both pages with voice alignment \(sync)")
                }
            }
        }
    }
}
