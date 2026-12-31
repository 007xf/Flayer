import AppKit
import SwiftUI
import Testing
@testable import Flayer

/// The leftovers of the online subtitle panel and settings: stale messages, the account row and the key field.
extension DriveStubSerial {
    @Suite(.serialized) @MainActor struct Settings073Group4Tests {
        /// A shipped view in an off-screen window, with its layout probes.
        @MainActor private final class Mounted {
            @MainActor final class Frames: ObservableObject {
                var values: [String: CGRect] = [:]
                @Published var inset: CGFloat = 0
            }
            private struct Root<Content: View>: View {
                @ObservedObject var frames: Frames
                let content: Content
                var body: some View {
                    content.padding(.top, frames.inset).frame(width: 580, height: 820)
                        .transaction { $0.animation = nil; $0.disablesAnimations = true }
                        .coordinateSpace(name: "flayerLayoutProbe")
                        .environment(\.flayerLayoutProbe) { name, rect in frames.values[name] = rect }
                        .environment(\.flayerTextScale, 1)
                        .environment(\.colorScheme, .light)
                }
            }
            let frames = Frames()
            let host: NSHostingView<AnyView>
            let window: NSWindow
            init<V: View>(_ view: V) {
                _ = NSApplication.shared
                host = NSHostingView(rootView: AnyView(Root(frames: frames, content: view)))
                let rect = NSRect(x: 0, y: 0, width: 580, height: 820)
                host.frame = rect
                window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: .aqua)
                window.contentView = host
            }
            func close() { window.contentView = nil; window.close() }
            func settle() async {
                for _ in 0..<3 {
                    host.layoutSubtreeIfNeeded()
                    await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
                }
                host.layoutSubtreeIfNeeded()
            }
            /// What the settings window does to the panel when it gives the key window back.
            func becomeKey() async {
                NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
                await settle()
            }
            /// The notice the mounted page shows now: the probes are collected afresh after a small move.
            func notices() async -> [String] {
                await settle()
                frames.values.removeAll()
                frames.inset += 8
                await settle()
                let prefix = "osub.panel.notice."
                return frames.values.keys.filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
            }
            var fields: [NSTextField] {
                func collect(_ view: NSView) -> [NSTextField] {
                    guard !view.isHidden else { return [] }
                    return ((view as? NSTextField).map { $0.isEditable ? [$0] : [] } ?? []) + view.subviews.flatMap(collect)
                }
                return collect(host)
            }
        }

        private func withSession(_ body: @MainActor (FlayerSession) async throws -> Void) async throws {
            let work = try ArtworkTestSupport.scratchFolder("osub-g4")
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
                        do { try await body(fixture.session) }
                        catch {
                            await fixture.coordinator.shutdown()
                            throw error
                        }
                        await fixture.coordinator.shutdown()
                    }
                }
            }
        }

        private struct Panel {
            let state: OnlineSubtitleState
            let client: OpenSubtitlesRESTClient
            let vault: Osub073Vault
            let view: Mounted
        }

        private var target: OnlineSubtitleState.Target { .init(url: Osub073.media, generation: 1, cacheGeneration: nil) }

        private func withPanel(key: String? = nil, token: String? = nil, builtIn: Bool = true,
                               _ body: @MainActor (Panel) async throws -> Void) async throws {
            try await withSession { session in
                let vault = Osub073Vault(key: key, token: token)
                let client = try Osub073.service(vault, builtIn: builtIn)
                let state = OnlineSubtitleState(defaults: nil, isolated: false, makeClient: { client })
                state.announce = { _ in }
                state.script = .all
                DriveStubProtocol.install(answers: [])
                let view = Mounted(FlayerOnlineSubtitlePanel(session: session, makeState: { _ in state }))
                defer { view.close() }
                await view.settle()
                try await body(Panel(state: state, client: client, vault: vault, view: view))
            }
        }

        private func search(_ panel: Panel, _ answers: [DriveStubProtocol.Answer]) async {
            DriveStubProtocol.install(answers: answers)
            let target = target, client = panel.client
            await panel.state.search(for: target, current: { target }, usingDetails: { url, codes, expired in
                try await client.searchDetails(mediaURL: url, languages: codes, onExpiry: expired)
            }).value
        }

        /// What signing in from 设置 does: the real client with a stubbed reply.
        private func signInFromSettings(_ panel: Panel) async throws {
            let reply = try Osub073.json(["token": Osub073.token, "base_url": Osub073.standard])
            DriveStubProtocol.install(answers: [.init(body: reply)])
            try await panel.client.login(username: "fixture", password: Osub073.token)
        }

        private var expired: String { OpenSubtitlesRESTError.signInExpired.localizedDescription }

        // MARK: R1 — a message that no longer holds

        /// The 401 is the existing tests' documented service reply, not measured at the service.
        @Test func signingInFromSettingsRemovesTheExpiryNoticeOfASearchWithResults() async throws {
            try await withPanel(token: Osub073.token) { panel in
                await search(panel, [.init(status: 401), .init(body: Osub073.rows)])
                #expect(!panel.state.hasToken && !panel.state.hits.isEmpty)
                #expect(await panel.view.notices() == [expired])
                await panel.view.becomeKey()
                #expect(await panel.view.notices() == [expired], "still signed out, so the notice still holds")
                try await signInFromSettings(panel)
                await panel.view.becomeKey()
                #expect(panel.state.hasToken)
                #expect(await panel.view.notices() == [])
                #expect(panel.view.frames.values["osub.panel.account.signedIn"] != nil)
            }
        }

        @Test func signingInKeepsTheNothingFoundHalfOfTheExpiryNotice() async throws {
            try await withPanel(token: Osub073.token) { panel in
                await search(panel, [.init(status: 401), .init(body: Osub073.empty)])
                let nothing = OnlineSubtitleRules.emptyMessage(.all)
                #expect(await panel.view.notices() == [expired + " " + nothing])
                try await signInFromSettings(panel)
                await panel.view.becomeKey()
                #expect(await panel.view.notices() == [nothing])
            }
        }

        @Test func signingInRemovesTheDownloadFailureThatTheExpiryCaused() async throws {
            try await withPanel(token: Osub073.token) { panel in
                await search(panel, [.init(body: Osub073.rows)])
                let hit = try #require(panel.state.hits.first), target = target, client = panel.client
                DriveStubProtocol.install(answers: [.init(status: 401)])
                let job = try #require(panel.state.download(hit, current: { target },
                    fetchDetails: { try await client.downloadDetails($0, onExpiry: $1) },
                    persist: { _, _ in Issue.record("nothing to write"); return Osub073.media },
                    attach: { _, generation in Issue.record("nothing to attach"); return generation },
                    didAttach: { Issue.record("nothing attached") }))
                await job.value
                #expect(await panel.view.notices() == [FL("下载失败：\(expired)")])
                try await signInFromSettings(panel)
                await panel.view.becomeKey()
                #expect(await panel.view.notices() == [])
            }
        }

        /// The stub refuses the connection with `notConnectedToInternet`; the panel shows its own words for that URL error.
        @Test func aNetworkFailureStaysAfterSigningIn() async throws {
            try await withPanel { panel in
                await search(panel, [.init(failure: .notConnectedToInternet)])
                let failure = FL("搜索失败：\(FL("当前无法连接网络。"))")
                #expect(await panel.view.notices() == [failure])
                try await signInFromSettings(panel)
                await panel.view.becomeKey()
                #expect(panel.state.hasToken)
                #expect(await panel.view.notices() == [failure])
            }
        }

        @Test func thePanelsOwnKeyResultStaysUntilTheKeyIsChangedElsewhere() async throws {
            try await withPanel(builtIn: false) { panel in
                let hint = FL("先填写你自己的 OpenSubtitles API Key。"), saved = FL("API Key 已保存到钥匙串")
                panel.state.saveKey(Osub073.saved)
                await panel.view.becomeKey()
                #expect(await panel.view.notices() == [saved])
                try panel.client.saveAPIKey(nil) // 移除 in 设置
                await panel.view.becomeKey()
                #expect(await panel.view.notices() == [hint])

                panel.state.saveKey(Osub073.saved)
                panel.state.saveKey(nil)
                await panel.view.becomeKey()
                #expect(await panel.view.notices() == [FL("已移除 API Key") + "\n" + hint])
                try panel.client.saveAPIKey(Osub073.saved) // 保存 in 设置
                await panel.view.becomeKey()
                #expect(await panel.view.notices() == [])
            }
        }

        @Test func aFailedKeyRemovalStaysWhenTheKeyIsChangedElsewhere() async throws {
            try await withPanel(key: Osub073.saved, builtIn: false) { panel in
                panel.vault.record.withLock { $0.refuseDelete = true }
                panel.state.saveKey(nil)
                let failure = FL("保存失败：\(OpenSubtitlesRESTError.credentialUnavailable.localizedDescription)")
                #expect(await panel.view.notices() == [failure])
                panel.vault.record.withLock { $0.refuseDelete = false }
                try panel.client.saveAPIKey(nil)
                await panel.view.becomeKey()
                #expect(await panel.view.notices() == [failure + "\n" + FL("先填写你自己的 OpenSubtitles API Key。")])
            }
        }

        // MARK: R2, R3 — wording

        @Test func theAccountRowIsTitledStatusAndNotWithThePluralSidebarWord() async throws {
            try await FlayerL10n.$override.withValue(.de) {
                try await withPanel { panel in
                    #expect(FL("状态") != FL("账号"))
                    let rows = panel.view.frames.values.keys.filter { $0.hasPrefix("settings.actionRow.control.") }
                    #expect(rows.contains("settings.actionRow.control." + FL("状态")), "\(rows)")
                    #expect(!rows.contains("settings.actionRow.control." + FL("账号")), "\(rows)")
                }
            }
        }

        @Test func signInWordingMatchesTheRestOfThePanel() {
            FlayerL10n.$override.withValue(.zhHant) { #expect(FL("未登录（可选）") == "未登入（可選）") }
            FlayerL10n.$override.withValue(.ja) { #expect(expired == "サインインの有効期限が切れました。もう一度サインインしてください。") }
        }

        // MARK: R4 — the key field of a self-compiled build

        @Test func theKeyFieldLooksAndSitsLikeTheAccountFields() async throws {
            let vault = Osub073Vault(), client = try Osub073.service(vault, builtIn: false)
            let view = Mounted(Form {
                OnlineSubtitleSettingsSection(
                    services: .init(signIn: { _, _ in }, signOut: {}, hasToken: { false }),
                    keyServices: .init(status: { client.keyStatus }, save: { try client.saveAPIKey($0) }),
                    isolated: false, bundledSubtitleKey: false, windowNotifications: NotificationCenter())
            }.settingsPageForm(width: 600))
            defer { view.close() }
            await view.settle()
            let fields = view.fields.sorted {
                $0.convert($0.bounds, to: view.host).minY < $1.convert($1.bounds, to: view.host).minY
            }
            try #require(fields.count == 3, "key, user name, password: \(fields.count)")
            let key = fields[0], name = fields[1]
            for field in fields {
                #expect(field.isBezeled == name.isBezeled && !field.isBezeled, "\(field.placeholderString ?? "")")
                #expect(field.bezelStyle == name.bezelStyle && field.drawsBackground == name.drawsBackground)
                #expect(field.alignment == .left || field.alignment == .natural, "alignment \(field.alignment.rawValue)")
            }
            let keyBox = key.convert(key.bounds, to: view.host), nameBox = name.convert(name.bounds, to: view.host)
            #expect(abs(keyBox.height - nameBox.height) <= 0.5, "\(keyBox) \(nameBox)")
            // The label takes the leading part of the row, so the field starts well inside it, as the user name field does.
            #expect(keyBox.minX > 60 && nameBox.minX > 60, "\(keyBox) \(nameBox)")
        }
    }
}
