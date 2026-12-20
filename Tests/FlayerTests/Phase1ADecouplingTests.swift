import AppKit
import Foundation
import Testing
@testable import Flayer

@MainActor
@Suite("Phase 1A Decoupling", .serialized)
struct Phase1ADecouplingTests {
    // MARK: - Helpers

    private func makeScratchFolder(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("flayer-p1a-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private final class FakeBrowserAccountsPreferences: BrowserAccountsPreferencesStore {
        var enabled = false
        var confirmedNoticeVersion = 0
        var browserName = ""
        var browserAccountLastRead: BrowserAccountsReadRecord?
        var youtubeBrowserReadPaused = false

        var browserAccountsSetting: GoogleBrowserLoginSetting {
            GoogleBrowserLoginSetting(enabled: enabled, confirmedNoticeVersion: confirmedNoticeVersion,
                                      chosen: YtDlpBrowser(rawValue: browserName))
        }

        var googleBrowserLogin: GoogleBrowserLoginSetting {
            var setting = browserAccountsSetting
            setting.enabled = setting.enabled && !youtubeBrowserReadPaused
            return setting
        }

        func disableBrowserAccounts() {
            enabled = false
        }

        func confirmBrowserAccountsConsent(browserName: String, noticeVersion: Int) {
            self.browserName = browserName
            self.confirmedNoticeVersion = noticeVersion
            self.enabled = true
        }

        func setBrowserAccountsBrowserName(_ name: String) {
            self.browserName = name
        }

        func setYouTubeBrowserReadPaused(_ paused: Bool) {
            self.youtubeBrowserReadPaused = paused
        }

        func recordBrowserAccountsRead(_ record: BrowserAccountsReadRecord) {
            self.browserAccountLastRead = record
            self.youtubeBrowserReadPaused = false
        }
    }

    private actor StubLiveToolRunner: LiveToolRunning {
        private(set) var callCount = 0

        func run(executable: URL, arguments: [String], timeout: TimeInterval, privateDirectory: URL?) async throws -> LiveToolOutput {
            callCount += 1
            return .init(stdout: Data(YouTubeBrowserSessionCheck.successMarker.utf8), exitCode: 0)
        }
    }

    // MARK: - 1. DriveBrowser pure dependency injection & composition-root policy adapter

    @Test func driveBrowserLiveFactoryWorksWithInjectedPolicyAndDynamicHistorySwitch() async throws {
        let root = try makeScratchFolder("drive-browser")
        defer { try? FileManager.default.removeItem(at: root) }

        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        defer { library.close() }

        var persistHistory = true
        let initialPolicy = DrivePicturePolicy(
            persistHistory: true,
            onlineMatching: false,
            onlineNoticeAcknowledged: false,
            frameReading: ["webdav-custom": false],
            networkMediaOpen: false
        )
        let services = DriveBrowserServices.live(
            library: library,
            initialPolicy: initialPolicy,
            recordsHistory: { persistHistory },
            drives: { [] },
            online: nil,
            remoteCache: nil
        )

        let mediaURL = root.appendingPathComponent("Episode 01.mkv")
        let source = MediaSource(url: mediaURL, kind: .file, title: "Episode 01")
        let path = DriveFileIdentity.libraryPath(for: source)

        let marked = await services.watch.setWatched([source], watched: true)
        #expect(!marked.historyOff)
        #expect(marked.marked == [path])
        let statesAfterMark = await services.watch.watchStates(for: [path])
        #expect(statesAfterMark[path]?.watched == true)

        // Flipping the injected closure dynamically refuses writes without touching global preferences.
        persistHistory = false
        let refused = await services.watch.setWatched([source], watched: false)
        #expect(refused == .refusedHistoryOff)
        let statesAfterRefusal = await services.watch.watchStates(for: [path])
        #expect(statesAfterRefusal[path]?.watched == true)

        // Online lookup respects injected policy (allowsOnlineLookup == false).
        let parsed = MediaTitleParser.parse(path: "Sample Show S01E01.mkv")
        let query = try #require(DriveLookupQuery(parsed: parsed, kind: .series))
        let outcome = await services.lookup.lookup(query, policy: initialPolicy)
        #expect(outcome == .notAllowed)
    }

    @Test func drivePicturePolicyPreferencesAdapterMapsAllFields() {
        var prefs = FlayerPreferences()
        prefs.persistHistory = false
        prefs.onlinePosterMatching = true
        prefs.onlinePosterNoticeVersion = FlayerPreferences.currentOnlinePosterNoticeVersion
        prefs.driveFrameReading = ["webdav-a": false, "quarkfs": true]

        let policy = DrivePicturePolicy(preferences: prefs, networkMediaOpen: true)
        #expect(!policy.persistHistory)
        #expect(policy.onlineMatching)
        #expect(policy.onlineNoticeAcknowledged)
        #expect(policy.frameReading == ["webdav-a": false, "quarkfs": true])
        #expect(policy.networkMediaOpen)
        #expect(!policy.allowsOnlineLookup)
        #expect(!policy.readsFrames(from: .remote(driveID: "webdav-a")))
        #expect(policy.readsFrames(from: .remote(driveID: "quarkfs")))
    }

    // MARK: - 2. FlayerUpdateChecker decoupled init & composition-root shared wiring

    @Test func updateCheckerDirectInitDefaultsIsolationOffAndHonorsInjectedFlags() async throws {
        var schedule = FlayerUpdateChecker.Schedule(automaticEnabled: true, lastCheck: nil, lastAnnouncedVersion: nil)
        var recordedChecks: [Date] = []
        var recordedAnnouncements: [String] = []
        let now = Date(timeIntervalSince1970: 1_767_225_600)

        let payload = Data(#"{"tag_name":"v0.9.0","html_url":"https://github.com/007xf/Flayer/releases/tag/v0.9.0","published_at":"2026-01-01T00:00:00Z","body":"Release notes"}"#.utf8)
        let checker = FlayerUpdateChecker(
            runningVersion: "0.8.0",
            readSchedule: { schedule },
            recordCheck: { schedule.lastCheck = $0; recordedChecks.append($0) },
            recordAnnouncement: { schedule.lastAnnouncedVersion = $0; recordedAnnouncements.append($0) },
            clock: { now },
            transport: { _, _ in .init(statusCode: 200, data: payload) }
        )

        let result = await checker.checkManually()
        guard case .newerAvailable(let release) = result else {
            Issue.record("Expected newerAvailable, got \(result)")
            return
        }
        #expect(release.version == "0.9.0")
        #expect(recordedChecks == [now])
        #expect(recordedAnnouncements == ["0.9.0"])

        let snapshotDisabled = FlayerUpdateChecker(
            runningVersion: "0.8.0",
            readSchedule: { schedule },
            recordCheck: { _ in },
            recordAnnouncement: { _ in },
            clock: { now },
            isSnapshot: { true },
            transport: { _, _ in Issue.record("Transport must not run when isolated"); return .init(statusCode: 500) }
        )
        #expect(await snapshotDisabled.checkManually() == .couldNotCheck(.disabled))
        #expect(await snapshotDisabled.checkAutomaticallyIfDue() == nil)
    }

    @Test func sharedUpdateCheckerObservesSnapshotModeViaCompositionRoot() async {
        let prior = FlayerSnapshotMode.isActive
        FlayerSnapshotMode.isActive = true
        defer { FlayerSnapshotMode.isActive = prior }

        #expect(await FlayerUpdateChecker.shared.checkManually() == .couldNotCheck(.disabled))
        #expect(await FlayerUpdateChecker.shared.checkAutomaticallyIfDue() == nil)
    }

    // MARK: - 3. OfflineWebDAV extension in Flayer/Model + pure OfflineWebDAVGrant in Media/Offline

    @Test func offlineWebDAVPermissionsAndGrantRevocationWorkThroughModelExtension() throws {
        let root = try makeScratchFolder("offline-webdav")
        defer { try? FileManager.default.removeItem(at: root) }

        let file = root.appendingPathComponent("prefs.json")
        let store = FlayerPreferencesStore(fileURL: file, mediaServerTokens: MemoryMediaServerTokenStore())
        let server = FlayerWebDAVServer(name: "Archive", baseURL: URL(string: "https://archive.example.invalid/media")!, userName: "")
        store.value.webDAVServers = [server]
        store.value.vodEnabled = true

        #expect(store.offlineExportPermission(for: server) == .playbackOnly)
        try store.setOfflineExportPermission(.clearPersonalFileExport, for: server)
        #expect(store.offlineExportPermission(for: server) == .clearPersonalFileExport)

        let source = try store.offlineSource(for: server)
        #expect(source.permissionIsCurrent())

        final class RevokeFlag: @unchecked Sendable { var revoked = false }
        let revokeFlag = RevokeFlag()
        let unregister = source.savedGrant?.onRevoke { revokeFlag.revoked = true }
        defer { unregister?() }

        let reloaded = FlayerPreferencesStore(fileURL: file, mediaServerTokens: MemoryMediaServerTokenStore())
        #expect(reloaded.offlineExportPermission(for: server) == .clearPersonalFileExport)

        // Revoking permission invalidates the live grant token and fires revocation callbacks.
        try store.setOfflineExportPermission(.playbackOnly, for: server)
        #expect(!source.permissionIsCurrent())
        #expect(revokeFlag.revoked)
        #expect(store.offlineExportPermission(for: server) == .playbackOnly)
    }

    // MARK: - 4. BrowserAccountsPaneModel decoupled via BrowserAccountsPreferencesStore

    @Test func browserAccountsPaneModelRunsAgainstPureProtocolStoreWithoutFlayerPreferences() async throws {
        let root = try makeScratchFolder("browser-accounts")
        defer { try? FileManager.default.removeItem(at: root) }

        let fakePrefs = FakeBrowserAccountsPreferences()
        let runner = StubLiveToolRunner()
        let checker = YouTubeBrowserSessionCheck(executable: root.appendingPathComponent("helper-stub"), runner: runner)
        let readAt = Date(timeIntervalSince1970: 1_767_225_600)
        let youtube = YouTubeBrowserAccountModel(checker: checker, now: { readAt })

        var ownStates: [String: AccountSignIn] = [:]
        var changedCallbacks = 0
        var clearedPlatforms: [String] = []

        let model = BrowserAccountsPaneModel(
            preferences: fakePrefs,
            youTube: youtube,
            defaultBrowser: { .safari },
            importBrowser: { _ in
                ownStates["bilibili"] = .signedIn
                return BrowserCookieImportReport(
                    platforms: ["bilibili": .imported(count: 2, state: .signedIn)],
                    hasYouTubeCookies: true,
                    readAt: readAt
                )
            },
            ownSignIn: { ownStates[$0.id] ?? .signedOut },
            clearOwnStore: { id in
                clearedPlatforms.append(id)
                ownStates[id] = .signedOut
            },
            onAccountsChanged: { changedCallbacks += 1 }
        )

        #expect(model.sectionState == .off)
        #expect(!model.isEnabled)

        model.requestEnabled(true)
        #expect(model.needsConsent)
        #expect(model.sectionState == .consentRequired)

        #expect(model.confirmConsent(browser: .chrome))
        #expect(model.isEnabled)
        #expect(model.chosenBrowser == .chrome)
        #expect(model.sectionState == .ready)

        model.chooseBrowser(.firefox)
        #expect(model.chosenBrowser == .firefox)
        #expect(fakePrefs.browserName == YtDlpBrowser.firefox.rawValue)

        await model.read()
        #expect(changedCallbacks == 1)
        #expect(model.lastReadBrowser == .firefox)
        #expect(model.lastReadAt == readAt)
        #expect(model.rows.first { $0.id == "bilibili" }?.state == .ownStore(.signedIn))
        #expect(await runner.callCount == 1)

        let signOutHint = await model.signOut(platformID: "youtube")
        #expect(signOutHint == BrowserAccountsPaneModel.youtubeSignOutHint)
        #expect(model.youtubeIsPaused)
        #expect(clearedPlatforms == ["youtube"])

        model.requestEnabled(false)
        #expect(!model.isEnabled)
        #expect(model.sectionState == .off)
    }

    @Test func browserAccountsFlayerPreferencesConvenienceInitPreservesPersistenceAndNotification() async throws {
        let root = try makeScratchFolder("browser-accounts-prefs")
        defer { try? FileManager.default.removeItem(at: root) }

        let prefsFile = root.appendingPathComponent("prefs.json")
        let store = FlayerPreferencesStore(fileURL: prefsFile, mediaServerTokens: MemoryMediaServerTokenStore())
        let runner = StubLiveToolRunner()
        let checker = YouTubeBrowserSessionCheck(executable: root.appendingPathComponent("helper-stub"), runner: runner)
        let readAt = Date(timeIntervalSince1970: 1_767_225_600)
        let youtube = YouTubeBrowserAccountModel(checker: checker, now: { readAt })

        let model = BrowserAccountsPaneModel(
            preferences: store,
            youTube: youtube,
            defaultBrowser: { .chrome },
            importBrowser: { _ in
                BrowserCookieImportReport(
                    platforms: ["bilibili": .imported(count: 1, state: .signedIn)],
                    hasYouTubeCookies: false,
                    readAt: readAt
                )
            },
            ownSignIn: { _ in .signedOut },
            clearOwnStore: { _ in }
        )

        final class Counter: @unchecked Sendable { var count = 0 }
        let counter = Counter()
        let token = NotificationCenter.default.addObserver(forName: FlayerAccountsFlow.changed, object: nil, queue: nil) { _ in
            counter.count += 1
        }
        defer { NotificationCenter.default.removeObserver(token) }

        model.requestEnabled(true)
        #expect(model.confirmConsent(browser: .chrome))
        await model.read()
        #expect(counter.count == 1)
        #expect(store.value.browserAccountLastRead?.browser == .chrome)
        #expect(store.value.googleBrowserLoginEnabled)
    }

    // MARK: - 5. OnlineArtworkService decoupled switches & isolation

    @Test func onlineArtworkSwitchAndIsolationFollowInjectedAndCompositionRootPolicy() {
        let localSwitch = OnlineArtworkSwitch(isOn: false)
        let service = OnlineArtworkService(
            transport: FakeArtworkTransport(),
            keys: .fake(),
            isSwitchOn: { localSwitch.isOn },
            isolated: false
        )
        #expect(!service.isEnabled)
        localSwitch.isOn = true
        #expect(service.isEnabled)
        #expect(!service.providers().isEmpty)

        let priorSnapshot = FlayerSnapshotMode.isActive
        FlayerSnapshotMode.isActive = true
        defer { FlayerSnapshotMode.isActive = priorSnapshot }
        #expect(ArtworkOnlineEnvironment.isIsolated)
        #expect(OnlineArtworkService(transport: FakeArtworkTransport(), keys: .fake()).providers().isEmpty)
    }

    // MARK: - 6. PictureEffectController pure Core API & VOD composition-root adapter

    @Test func pictureEffectControllerTemporaryAnimeChainIsCoreOwnedAndMapsToVodPlayerError() async throws {
        let rig = PictureEffectControllerTests.Rig(mode: .smart)
        let genericURL = URL(string: "https://media.example.invalid/episode-1.mkv")!
        let vodURL = try #require(VodURLCodec.encode(VodStableIdentity(titleKey: "sample-show", episodeNumber: 1, displayName: "Episode 01")))

        var allowed = true
        var clearedURLs: [URL] = []
        rig.controller.onVodChainCleared = { clearedURLs.append($0) }

        // Pure Core API works on arbitrary URLs with injected predicate.
        rig.host.media?.sourceURL = genericURL
        await rig.controller.fileDidOpen()
        #expect(rig.controller.temporaryAnimeChainRejection(.a, for: genericURL, isAllowedURL: { _ in false }) == .sourceMismatch)
        #expect(rig.controller.temporaryAnimeChainRejection(.a, for: genericURL, isAllowedURL: { _ in allowed }) == nil)
        #expect(rig.controller.selectTemporaryAnimeChain(.b, for: genericURL, isAllowedURL: { _ in allowed }))
        await rig.controller.waitForIdle()
        #expect(rig.controller.appliedInputs?.mode == .anime)
        #expect(rig.controller.appliedInputs?.animeChain == .b)
        #expect(rig.controller.settings?.mode == .smart)

        // Re-opening when the dynamic predicate flips false clears the temporary override.
        allowed = false
        await rig.controller.fileDidOpen()
        #expect(clearedURLs == [genericURL])
        #expect(rig.controller.appliedInputs?.mode == .smart)

        // Composition-root VOD adapter maps Core rejections to VodPlayerError accurately.
        #expect(rig.controller.vodSelectionError(.a, for: genericURL) == .notVodPlayback)

        rig.host.media?.sourceURL = vodURL
        await rig.controller.fileDidOpen()
        #expect(rig.controller.vodSelectionError(.a, for: vodURL) == nil)
        #expect(rig.controller.selectVodChain(.a, for: vodURL))
        await rig.controller.waitForIdle()

        rig.host.media?.isAudioOnly = true
        #expect(rig.controller.vodSelectionError(.a, for: vodURL) == .effectsUnavailable)
        rig.host.media?.isAudioOnly = false

        var custom = PictureEffectSettings()
        custom.mode = .custom
        rig.controller.apply(settings: custom)
        await rig.controller.waitForIdle()
        #expect(rig.controller.vodSelectionError(.a, for: vodURL) == .incompatiblePictureMode)
        #expect(clearedURLs.last == vodURL)
    }

    // MARK: - 7. MediaLibrary decoupled subtitle cache location policy

    @Test func mediaLibrarySubtitleCachesFollowExplicitFlagInsteadOfUITestGlobal() throws {
        let root = try makeScratchFolder("library-caches")
        defer { try? FileManager.default.removeItem(at: root) }

        let uiRoot = try FlayerUITestEnvironment.prepareRoot(in: root.appendingPathComponent("ui-root", isDirectory: true))
        let dbDir = root.appendingPathComponent("db", isDirectory: true)
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        let dbURL = dbDir.appendingPathComponent("library.sqlite")

        FlayerUITestEnvironment.$renderRoot.withValue(uiRoot) {
            let besideLibrary = MediaLibrary(databaseURL: dbURL)
            defer { besideLibrary.close() }
            #expect(besideLibrary.subtitleCaches.online.standardizedFileURL ==
                    dbDir.appendingPathComponent("OnlineSubtitles", isDirectory: true).standardizedFileURL)

            let appCacheLibrary = MediaLibrary(databaseURL: dbURL, useApplicationSubtitleCaches: true)
            defer { appCacheLibrary.close() }
            #expect(appCacheLibrary.subtitleCaches.online.standardizedFileURL ==
                    FlayerSubtitleCaches.application.online.standardizedFileURL)
            #expect(appCacheLibrary.subtitleCaches.online.standardizedFileURL !=
                    besideLibrary.subtitleCaches.online.standardizedFileURL)
        }
    }

    // MARK: - 8. Phase 4B: FlayerPlatformActions parity & CinemaVolumeMonitor without AppKit import

    @Test func platformActionsNotificationConstantsMatchAppKitExactly() {
        #expect(FlayerPlatformActions.appWillTerminateNotification == NSApplication.willTerminateNotification)
        #expect(FlayerPlatformActions.volumeDidMountNotification == NSWorkspace.didMountNotification)
        #expect(FlayerPlatformActions.volumeDidUnmountNotification == NSWorkspace.didUnmountNotification)
        #expect(FlayerPlatformActions.volumeURLUserInfoKey == NSWorkspace.volumeURLUserInfoKey)
    }

    @Test func cinemaVolumeMonitorReceivesMountAndUnmountEventsWithoutAppKitImport() {
        let center = NotificationCenter()
        let monitor = CinemaVolumeMonitor(notificationCenter: center)
        var events: [CinemaVolumeMonitor.Event] = []
        monitor.start { events.append($0) }
        defer { monitor.stop() }

        let driveURL = URL(fileURLWithPath: "/Volumes/FixtureDrive", isDirectory: true)
        center.post(
            name: NSWorkspace.didMountNotification,
            object: nil,
            userInfo: [NSWorkspace.volumeURLUserInfoKey: driveURL]
        )
        center.post(
            name: NSWorkspace.didUnmountNotification,
            object: nil,
            userInfo: [NSWorkspace.volumeURLUserInfoKey: driveURL]
        )

        #expect(events == [.mounted(driveURL.standardizedFileURL), .unmounted(driveURL.standardizedFileURL)])
    }

    // MARK: - 9. Phase 5/8: MediaTitleParser trailing & embedded newline parity with ICU $

    @Test func mediaTitleParserMatchesICUNewlineSemanticsOnCRCChannelCodecAndUnusableStems() {
        let parsers: [(String, (String) -> ParsedMediaTitle)] = [
            ("video", { MediaTitleParser.parse(path: $0) }),
            ("audio061", { MediaTitleParserAudio061.parse(path: $0) })
        ]

        for (label, parse) in parsers {
            // Single trailing newline (\n, \r\n, \u{000B}) matches ICU $ for CRC, channel, and codec tokens.
            #expect(parse("Starlight Runner A1B2C3D4\n 1080p.mkv").title == "Starlight Runner", "\(label) CRC + LF")
            #expect(parse("Starlight Runner A1B2C3D4\r\n 1080p.mkv").title == "Starlight Runner", "\(label) CRC + CRLF")
            #expect(parse("Starlight Runner A1B2C3D4\u{000B} 1080p.mkv").title == "Starlight Runner", "\(label) CRC + VT")
            #expect(parse("Starlight Runner 5.1\n 1080p.mkv").title == "Starlight Runner", "\(label) channel + LF")
            #expect(parse("Starlight Runner 5.1\r\n 1080p.mkv").title == "Starlight Runner", "\(label) channel + CRLF")
            #expect(parse("Starlight Runner 5.1\n-GRP 1080p.mkv").title == "Starlight Runner", "\(label) channel hyphen head + LF")
            #expect(parse("Starlight Runner x264\n 1080p.mkv").title == "Starlight Runner", "\(label) codec + LF")
            #expect(parse("Starlight Runner x264\n-GRP 1080p.mkv").title == "Starlight Runner", "\(label) codec hyphen head + LF")

            // Double trailing newline or embedded newline must NOT match ICU $.
            #expect(parse("Starlight Runner A1B2C3D4\n\n 1080p.mkv").title == "Starlight Runner A1B2C3D4\n\n", "\(label) CRC + double LF")
            #expect(parse("Starlight Runner A1B2\nC3D4 1080p.mkv").title == "Starlight Runner A1B2\nC3D4", "\(label) CRC embedded LF")
            #expect(parse("Starlight Runner 5.1\n\n 1080p.mkv").title == "Starlight Runner 5.1\n\n", "\(label) channel + double LF")
            #expect(parse("Starlight Runner x264\n\n 1080p.mkv").title == "Starlight Runner x264\n\n", "\(label) codec + double LF")

            // Unusable stems (generic word and UUID) match single trailing newline, reject double trailing newline.
            let genericSingle = parse("video\n 1080p.mkv")
            #expect(genericSingle.title.isEmpty && genericSingle.kind == .unknown, "\(label) generic unusable stem + LF")
            let uuidSingle = parse("12345678-1234-1234-1234-123456789abc\n 1080p.mkv")
            #expect(uuidSingle.title.isEmpty && uuidSingle.kind == .unknown, "\(label) UUID unusable stem + LF")
            let genericDouble = parse("video\n\n 1080p.mkv")
            #expect(genericDouble.title == "video\n\n" && genericDouble.kind == .movie, "\(label) generic stem + double LF")
        }

        // Pack-count regex ("全12集\n") matches single trailing newline in main parser.
        let packWithNewline = MediaTitleParser.parse(path: "星光行者 全12集\n 1080p.mkv")
        #expect(packWithNewline.title == "星光行者")
        #expect(packWithNewline.episodeCount == 12)
    }
}
