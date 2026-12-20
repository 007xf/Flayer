import Foundation
import Testing
@testable import Flayer

/// The hand-off coordinator against the recording fake seam. No test here (or anywhere) uses the live seam: it would launch applications.
@Suite("Hand-off coordinator", .serialized)
@MainActor
struct HandoffCoordinatorTests {
    static let hash = "0102030405060708090a0b0c0d0e0f1011121314"
    static let magnetLink = "magnet:?xt=urn:btih:\(hash)&dn=%E6%97%B6%E8%BD%A8%E4%B9%8B%E9%97%A8&tr=udp%3A%2F%2Ftracker.example.invalid%3A80"
    static let shareLink = "https://pan.quark.cn/s/a1b2c3d4e5f6"

    static func app(_ identifier: String, _ name: String) -> HandoffApplication {
        HandoffApplication(url: URL(fileURLWithPath: "/Fixture/Applications/\(name).app"), bundleIdentifier: identifier, displayName: name)
    }

    static let qbit = app("org.qbittorrent.qBittorrent", "qBittorrent")
    static let transmission = app("org.m0k.transmission", "Transmission")
    static let cloud = app("com.quark.clouddrive.desktop", "Cloud Drive")

    /// Mutable answers the injected closures read.
    @MainActor final class Switches {
        var helperInstalled = true
        var chineseInterface = true
    }

    @MainActor struct Fixture {
        let system: FakeHandoffSystem
        let switches: Switches
        let store: FlayerPreferencesStore
        let coordinator: HandoffCoordinator
        let folder: URL
        let preferencesFile: URL

        init(cloudInMagnetList: Bool = true, cloudInFileList: Bool = true, cloudInstalled: Bool = true) throws {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-handoff-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            preferencesFile = folder.appendingPathComponent("preferences.json")
            let fake = FakeHandoffSystem()
            let answers = Switches()
            let preferences = FlayerPreferencesStore(fileURL: preferencesFile)
            let flayer = HandoffApplication(url: fake.ownBundleURL, bundleIdentifier: fake.ownBundleIdentifier, displayName: "Flayer")
            let flayerCopy = HandoffApplication(url: fake.ownBundleURL, bundleIdentifier: "org.flayer.other-id", displayName: "Flayer")
            fake.handlers["magnet"] = [flayer] + (cloudInMagnetList ? [HandoffCoordinatorTests.cloud] : []) + [HandoffCoordinatorTests.qbit, HandoffCoordinatorTests.transmission, flayerCopy]
            fake.handlers["torrent"] = [flayerCopy] + (cloudInFileList ? [HandoffCoordinatorTests.cloud] : []) + [HandoffCoordinatorTests.qbit]
            if cloudInstalled { fake.installed[HandoffCoordinatorTests.cloud.bundleIdentifier!] = HandoffCoordinatorTests.cloud }
            let targets = HandoffTargets(system: fake, cloudHelperInstalled: { answers.helperInstalled },
                                         prefersCloudByLanguage: { answers.chineseInterface })
            system = fake
            switches = answers
            store = preferences
            coordinator = HandoffCoordinator(system: fake, targets: targets, preferences: preferences)
        }

        func remove() { try? FileManager.default.removeItem(at: folder) }

        var torrentFile: URL { folder.appendingPathComponent("时轨之门.torrent") }
        var magnet: HandoffItem { .magnet(HandoffRecogniser.parseMagnet(HandoffCoordinatorTests.magnetLink)!) }
        func share(code: String? = "ab12") -> HandoffItem {
            .shareLink(HandoffShareLink(link: HandoffCoordinatorTests.shareLink, shareID: "a1b2c3d4e5f6", extractionCode: code))
        }

        /// Submits one item and confirms `bundleIdentifier`; returns the outcome. The recorded actions are in `system.actions`.
        func handOff(_ item: HandoffItem, to bundleIdentifier: String, origin: HandoffOrigin = .inApp) async throws -> HandoffOutcome {
            coordinator.submit([item], origin: origin)
            await coordinator.waitUntilIdle()
            let request = try #require(coordinator.pending)
            let target = try #require(request.candidates.first { $0.bundleIdentifier == bundleIdentifier })
            system.clearCalls()
            return try #require(await coordinator.confirm(target: target, rememberChoice: false))
        }
    }

    // MARK: Each item kind x each target kind

    @Test func panSouProvenanceIsReadableAndNeitherConfirmationCanRememberIt() async throws {
        // Reuse this suite's parser fixture. Only FakeHandoffSystem sees the copy and launch.
        let share = try #require(VodPanSouShare(Self.shareLink, extractionCode: nil))
        for batch in [false, true] {
            let f = try Fixture()
            defer { f.remove() }
            f.store.value.vodEnabled = true
            f.store.value.setVodOptIn(.panSou, to: true)
            f.store.value.handoffApplicationBundleID = Self.transmission.bundleIdentifier
            f.store.value.handoffMode = .local
            f.store.value.handoffSkipConfirmation = false
            let before = try Data(contentsOf: f.preferencesFile)
            let request = try f.coordinator.submitPanSou(share)
            #expect(request.isPanSou && f.coordinator.pending?.isPanSou == true)
            let target = try #require(request.candidates.first)
            var ids = [request.id]
            if batch { ids.append(try f.coordinator.submitPanSou(share).id) }
            f.coordinator.submit([f.share()], origin: .external)
            #expect(f.coordinator.pendingBatch.map(\.id) == ids)
            if batch {
                _ = await f.coordinator.confirmBatch(target: target, rememberChoice: true, shown: ids)
            } else {
                _ = await f.coordinator.confirm(target: target, rememberChoice: true)
            }
            for id in ids {
                guard case .handedOff = f.coordinator.outcome(for: id) else {
                    Issue.record("Expected a confirmed fake hand-off")
                    continue
                }
            }
            #expect(f.coordinator.pending?.isPanSou == false)
            #expect(!f.store.value.handoffSkipConfirmation)
            #expect(f.store.value.handoffApplicationBundleID == Self.transmission.bundleIdentifier)
            #expect(f.store.value.handoffMode == .local)
            #expect(try Data(contentsOf: f.preferencesFile) == before)
        }
    }

    @Test func aMagnetLinkGoesToAClientAsAURL() async throws {
        let f = try Fixture(); defer { f.remove() }
        let outcome = try await f.handOff(f.magnet, to: Self.qbit.bundleIdentifier!)
        #expect(f.system.actions == [.open([URL(string: Self.magnetLink)!], applicationURL: Self.qbit.url)])
        guard case .handedOff(let name, let instruction) = outcome else { Issue.record("\(outcome)"); return }
        #expect(name == "qBittorrent")
        #expect(!instruction.isEmpty)
    }

    @Test func aMagnetLinkGoesToTheCloudClientAsAURLWhenTheSystemListsIt() async throws {
        let f = try Fixture(); defer { f.remove() }
        _ = try await f.handOff(f.magnet, to: Self.cloud.bundleIdentifier!)
        #expect(f.system.actions == [.open([URL(string: Self.magnetLink)!], applicationURL: Self.cloud.url)])
    }

    @Test func aCloudClientNotListedForMagnetLinksGetsCopyAndOpen() async throws {
        let f = try Fixture(cloudInMagnetList: false); defer { f.remove() }
        let outcome = try await f.handOff(f.magnet, to: Self.cloud.bundleIdentifier!)
        #expect(f.system.actions == [.copy(Self.magnetLink), .openApplication(Self.cloud.url)])
        guard case .handedOff(_, let instruction) = outcome else { Issue.record("\(outcome)"); return }
        #expect(!instruction.isEmpty)
    }

    @Test func aTorrentFileIsOpenedWithAClientThatTheSystemListsForIt() async throws {
        let f = try Fixture(); defer { f.remove() }
        _ = try await f.handOff(.torrentFile(f.torrentFile), to: Self.qbit.bundleIdentifier!)
        #expect(f.system.actions == [.open([f.torrentFile], applicationURL: Self.qbit.url)])
    }

    @Test func aTorrentFileIsOpenedWithTheCloudClientWhenTheSystemListsIt() async throws {
        let f = try Fixture(); defer { f.remove() }
        _ = try await f.handOff(.torrentFile(f.torrentFile), to: Self.cloud.bundleIdentifier!)
        #expect(f.system.actions == [.open([f.torrentFile], applicationURL: Self.cloud.url)])
    }

    @Test func aTorrentFileForAnApplicationNotListedForItIsRevealedAndTheApplicationOpened() async throws {
        let f = try Fixture(cloudInFileList: false); defer { f.remove() }
        _ = try await f.handOff(.torrentFile(f.torrentFile), to: Self.cloud.bundleIdentifier!)
        #expect(f.system.actions == [.reveal([f.torrentFile]), .openApplication(Self.cloud.url)])
        // A client that takes magnet links but is not listed for the file gets the same treatment.
        _ = try await f.handOff(.torrentFile(f.torrentFile), to: Self.transmission.bundleIdentifier!)
        #expect(f.system.actions == [.reveal([f.torrentFile]), .openApplication(Self.transmission.url)])
    }

    @Test func aShareLinkIsCopiedWithItsExtractionCodeOnASecondLine() async throws {
        let f = try Fixture(); defer { f.remove() }
        let outcome = try await f.handOff(f.share(), to: Self.cloud.bundleIdentifier!)
        #expect(f.system.actions == [.copy(Self.shareLink + "\n提取码：ab12"), .openApplication(Self.cloud.url)])
        guard case .handedOff = outcome else { Issue.record("\(outcome)"); return }
    }

    @Test func aShareLinkWithoutACodeIsCopiedAlone() async throws {
        let f = try Fixture(); defer { f.remove() }
        _ = try await f.handOff(f.share(code: nil), to: Self.cloud.bundleIdentifier!)
        #expect(f.system.actions == [.copy(Self.shareLink), .openApplication(Self.cloud.url)])
    }

    @Test func aShareLinkOffersOnlyTheCloudClient() throws {
        let f = try Fixture(); defer { f.remove() }
        f.coordinator.submit([f.share()], origin: .inApp)
        let request = try #require(f.coordinator.pending)
        #expect(request.candidates.map(\.bundleIdentifier) == [Self.cloud.bundleIdentifier!])
        #expect(request.extractionCode == "ab12")
        #expect(HandoffGuidance.playWhileDownloading(for: request.candidates[0]) == nil)
    }

    @Test func nothingElseIsCalledBeyondTheHandOff() async throws {
        let f = try Fixture(); defer { f.remove() }
        f.coordinator.submit([f.magnet], origin: .inApp)
        // Building the request only asks the system; nothing is opened, copied or revealed before the user confirms.
        #expect(f.system.actions.isEmpty)
        f.coordinator.cancel()
        #expect(f.system.actions.isEmpty)
        #expect(f.coordinator.pending == nil)
    }

    // MARK: Candidates

    @Test func flayerIsNeverACandidate() throws {
        let f = try Fixture(); defer { f.remove() }
        for item in [f.magnet, .torrentFile(f.torrentFile), f.share()] {
            f.coordinator.submit([item], origin: .inApp)
            let request = try #require(f.coordinator.pending)
            #expect(!request.candidates.contains { $0.bundleIdentifier == f.system.ownBundleIdentifier }, "own bundle identifier")
            #expect(!request.candidates.contains { $0.bundleIdentifier == "org.flayer.other-id" }, "same bundle URL under another identifier")
            #expect(!request.candidates.contains { $0.applicationURL == f.system.ownBundleURL })
            f.coordinator.cancel()
        }
    }

    @Test func candidatesKeepTheSystemsOrderAndKinds() throws {
        let f = try Fixture(); defer { f.remove() }
        f.coordinator.submit([f.magnet], origin: .inApp)
        let request = try #require(f.coordinator.pending)
        #expect(request.candidates.map(\.displayName) == ["Cloud Drive", "qBittorrent", "Transmission"])
        #expect(request.candidates.map(\.kind) == [.cloudDrive, .bitTorrentClient, .bitTorrentClient])
        #expect(request.displayName == "时轨之门", "the cleaned dn name is shown")
        #expect(HandoffGuidance.playWhileDownloading(for: request.candidates[1])?.contains("按顺序下载") == true)  // l10n-ignore
        #expect(HandoffGuidance.playWhileDownloading(for: request.candidates[2]) != nil)
        #expect(HandoffGuidance.playWhileDownloading(for: request.candidates[0]) == nil)
    }

    @Test func noCandidateGivesTheNothingFoundOutcome() throws {
        let f = try Fixture(); defer { f.remove() }
        f.system.handlers = [:]
        f.system.installed = [:]
        f.coordinator.submit([f.magnet, .torrentFile(f.torrentFile)], origin: .inApp)
        #expect(f.coordinator.pending == nil)
        #expect(f.system.actions.isEmpty)
        #expect(f.coordinator.lastOutcome == .noApplicationFound(message: HandoffInstructions.nothingFound))
    }

    @Test func withTheCloudModeUnavailableCloudCandidatesAndShareLinksAreHidden() async throws {
        // 1. The helper is not installed.
        let f = try Fixture(); defer { f.remove() }
        f.switches.helperInstalled = false
        #expect(!f.coordinator.cloudAvailable)
        f.coordinator.submit([f.magnet], origin: .inApp)
        #expect(try #require(f.coordinator.pending).candidates.map(\.displayName) == ["qBittorrent", "Transmission"])
        f.coordinator.cancel()
        f.coordinator.submit([.torrentFile(f.torrentFile)], origin: .inApp)
        #expect(!(try #require(f.coordinator.pending).candidates.contains { $0.kind == .cloudDrive }))
        f.coordinator.cancel()
        let text = "\(Self.shareLink) 提取码：ab12 \(Self.magnetLink)"
        #expect(f.coordinator.recognise(in: text).map(\.kind) == [.magnet], "share links are not recognised")
        f.coordinator.submit([f.share()], origin: .inApp)
        #expect(f.coordinator.pending == nil)
        #expect(f.coordinator.lastOutcome == .noApplicationFound(message: HandoffInstructions.nothingFound))
        // 2. The helper is installed but the client does not resolve by bundle identifier.
        let g = try Fixture(cloudInstalled: false); defer { g.remove() }
        #expect(!g.coordinator.cloudAvailable)
        g.coordinator.submit([g.magnet], origin: .inApp)
        #expect(try #require(g.coordinator.pending).candidates.map(\.displayName) == ["qBittorrent", "Transmission"])
        #expect(g.coordinator.recognise(in: text).map(\.kind) == [.magnet])
        // 3. Both there: available.
        let h = try Fixture(); defer { h.remove() }
        #expect(h.coordinator.cloudAvailable)
        #expect(h.coordinator.recognise(in: text).map(\.kind) == [.shareLink, .magnet])
    }

    // MARK: Default choice

    @Test func theDefaultFollowsTheLanguageAndTheCloudModeAvailability() throws {
        let f = try Fixture(); defer { f.remove() }
        func preselected(_ item: HandoffItem) throws -> String? {
            f.coordinator.submit([item], origin: .inApp)
            defer { f.coordinator.cancel() }
            return try #require(f.coordinator.pending).preselected?.displayName
        }
        f.switches.chineseInterface = true
        #expect(try preselected(f.magnet) == "Cloud Drive", "Simplified Chinese with the cloud mode available")
        f.switches.chineseInterface = false
        #expect(try preselected(f.magnet) == "qBittorrent", "another language")
        f.switches.chineseInterface = true
        f.switches.helperInstalled = false
        #expect(try preselected(f.magnet) == "qBittorrent", "the cloud mode is not available")
    }

    @Test func theModeAndTheChosenApplicationOverrideTheDefault() throws {
        let f = try Fixture(); defer { f.remove() }
        func preselected() throws -> String? {
            f.coordinator.submit([f.magnet], origin: .inApp)
            defer { f.coordinator.cancel() }
            return try #require(f.coordinator.pending).preselected?.displayName
        }
        f.switches.chineseInterface = false
        f.store.value.handoffMode = .cloud
        #expect(try preselected() == "Cloud Drive")
        f.switches.chineseInterface = true
        f.store.value.handoffMode = .local
        #expect(try preselected() == "qBittorrent")
        f.store.value.handoffMode = .automatic
        f.store.value.handoffApplicationBundleID = Self.transmission.bundleIdentifier!
        #expect(try preselected() == "Transmission", "the user's application wins")
        f.store.value.handoffApplicationBundleID = "org.example.removed"
        #expect(try preselected() == "Cloud Drive", "an application that is gone falls back to the mode")
    }

    @Test func theModePickerIsNotOverriddenByAStoredApplicationOfTheOtherKind() throws {
        let f = try Fixture(); defer { f.remove() }
        func preselected() throws -> String? {
            f.coordinator.submit([f.magnet], origin: .inApp)
            defer { f.coordinator.cancel() }
            return try #require(f.coordinator.pending).preselected?.displayName
        }
        f.switches.chineseInterface = false
        // Case 1: a downloader is stored, then the mode is set to the cloud client.
        f.store.value.handoffApplicationBundleID = Self.transmission.bundleIdentifier!
        f.store.value.handoffMode = .cloud
        #expect(try preselected() == "Cloud Drive")
        // Case 2: the cloud client is stored, then the mode is set to the local clients.
        f.store.value.handoffApplicationBundleID = "com.quark.clouddrive.desktop"
        f.store.value.handoffMode = .local
        #expect(try preselected() == "qBittorrent")
        // Automatic accepts a stored application of either kind.
        f.store.value.handoffMode = .automatic
        #expect(try preselected() == "Cloud Drive")
        // With the skip flag a mismatching stored application no longer sends items on without asking.
        f.store.value.handoffSkipConfirmation = true
        f.store.value.handoffMode = .local
        f.coordinator.submit([f.magnet], origin: .inApp)
        #expect(f.coordinator.pending != nil)
        #expect(f.system.actions.isEmpty)
        f.coordinator.cancel()
        // Picking a downloader in the settings while the mode is the cloud client switches the mode.
        #expect(HandoffSettingsInputs.mode(afterPickingDownloader: Self.transmission.bundleIdentifier!, current: .cloud, automaticPrefersCloud: false) == .local)
        #expect(HandoffSettingsInputs.mode(afterPickingDownloader: "", current: .cloud, automaticPrefersCloud: false) == .cloud)
        #expect(HandoffSettingsInputs.mode(afterPickingDownloader: Self.transmission.bundleIdentifier!, current: .automatic, automaticPrefersCloud: false) == .automatic)
        // C2: automatic that resolves to the cloud client becomes the explicit local mode, or the picker would show the cloud.
        #expect(HandoffSettingsInputs.mode(afterPickingDownloader: Self.transmission.bundleIdentifier!, current: .automatic, automaticPrefersCloud: true) == .local)
    }

    @Test func rememberingACloudChoiceUnderAutomaticInANonChineseInterfaceMakesTheModeExplicit() async throws {
        let f = try Fixture(); defer { f.remove() }
        f.switches.chineseInterface = false
        f.store.value.handoffMode = .automatic
        f.coordinator.submit([f.magnet], origin: .inApp)
        let cloud = try #require(f.coordinator.pending?.candidates.first { $0.kind == .cloudDrive })
        _ = await f.coordinator.confirm(target: cloud, rememberChoice: true)
        #expect(f.store.value.handoffMode == .cloud)
        let inputs = HandoffSettingsInputs(applications: [cloud], cloudApplicationName: cloud.displayName, automaticPrefersCloud: f.coordinator.automaticPrefersCloud)
        #expect(inputs.shownMode(stored: f.store.value.handoffMode) == .cloud, "the picker agrees with where hand-offs go")
    }

    @Test func underAutomaticThePickerAndThePreselectedTargetAgreeForAStoredApplicationOfEitherKind() throws {
        let f = try Fixture(); defer { f.remove() }
        f.store.value.handoffMode = .automatic
        for chinese in [true, false] {
            f.switches.chineseInterface = chinese
            for stored in [Self.transmission.bundleIdentifier!, "com.quark.clouddrive.desktop"] {
                f.store.value.handoffApplicationBundleID = stored
                f.coordinator.submit([f.magnet], origin: .inApp)
                let pending = try #require(f.coordinator.pending)
                defer { f.coordinator.cancel() }
                let inputs = HandoffSettingsInputs.live(f.coordinator)
                let shown = inputs.shownMode(stored: f.store.value.handoffMode, storedBundleID: f.store.value.handoffApplicationBundleID)
                #expect(HandoffTargets.kind(of: shown) == pending.preselected?.kind, "chinese: \(chinese), stored: \(stored)")
            }
        }
    }

    @Test func rememberingAChoiceOfTheOtherKindKeepsTheModeInStep() async throws {
        let f = try Fixture(); defer { f.remove() }
        f.switches.chineseInterface = false
        f.store.value.handoffMode = .local
        f.coordinator.submit([f.magnet], origin: .inApp)
        let cloud = try #require(f.coordinator.pending?.candidates.first { $0.kind == .cloudDrive })
        _ = await f.coordinator.confirm(target: cloud, rememberChoice: true)
        #expect(f.store.value.handoffMode == .cloud, "otherwise the remembered cloud client would be ignored")
        f.coordinator.submit([f.magnet], origin: .inApp)
        await f.coordinator.waitUntilIdle()
        #expect(f.coordinator.pending == nil, "it now runs without asking")
        #expect(f.system.actions.count == 2)
    }

    // MARK: Asking, and not asking

    @Test func withoutTheStoredChoiceEveryRequestAsksFirst() async throws {
        let f = try Fixture(); defer { f.remove() }
        f.coordinator.submit([f.magnet], origin: .inApp)
        await f.coordinator.waitUntilIdle()
        #expect(f.coordinator.pending != nil)
        #expect(f.system.actions.isEmpty)
    }

    @Test func rememberingTheChoiceStoresOnlyTheApplicationAndTheFlag() async throws {
        let f = try Fixture(); defer { f.remove() }
        f.coordinator.submit([f.magnet], origin: .inApp)
        let target = try #require(f.coordinator.pending?.candidates.first { $0.displayName == "Transmission" })
        _ = await f.coordinator.confirm(target: target, rememberChoice: true)
        #expect(f.store.value.handoffApplicationBundleID == "org.m0k.transmission")
        #expect(f.store.value.handoffSkipConfirmation)
        let stored = try String(contentsOf: f.preferencesFile, encoding: .utf8)
        #expect(!stored.contains(Self.hash) && !stored.contains("tracker.example.invalid"))
    }

    @Test func withTheStoredChoiceARequestFromInsideTheAppRunsAtOnce() async throws {
        let f = try Fixture(); defer { f.remove() }
        f.store.value.handoffSkipConfirmation = true
        f.store.value.handoffApplicationBundleID = Self.qbit.bundleIdentifier!
        f.coordinator.submit([f.magnet], origin: .inApp)
        await f.coordinator.waitUntilIdle()
        #expect(f.coordinator.pending == nil)
        #expect(f.system.actions == [.open([URL(string: Self.magnetLink)!], applicationURL: Self.qbit.url)])
        guard case .handedOff(let name, _)? = f.coordinator.lastOutcome else { Issue.record("\(String(describing: f.coordinator.lastOutcome))"); return }
        #expect(name == "qBittorrent")
    }

    @Test func rememberedCloudPasteKeepsAllLinksAndStopsBeforeAnExternalRequest() async throws {
        let f = try Fixture(cloudInMagnetList: false); defer { f.remove() }
        f.store.value.handoffSkipConfirmation = true
        f.store.value.handoffApplicationBundleID = Self.cloud.bundleIdentifier
        let second = otherMagnet("a")
        let secondText = try #require(HandoffCoordinator.pasteboardText(second))
        var notifications = 0
        f.coordinator.didHandOffWithoutAsking = { _, _, _ in notifications += 1 }
        f.coordinator.submit([f.magnet, second], origin: .inApp)
        let external = otherMagnet("b")
        f.coordinator.submit([external], origin: .external)
        f.coordinator.submit([otherMagnet("c")], origin: .inApp)
        await f.coordinator.waitUntilIdle()

        #expect(f.system.actions == [.copy(Self.magnetLink + "\n" + secondText), .openApplication(Self.cloud.url)])
        #expect(notifications == 1)
        #expect(f.coordinator.pending?.item == external)
        #expect(f.coordinator.queuedCount == 1)
    }

    @Test func aRequestFromOutsideTheAppAlwaysAsksWhateverThePreferenceSays() async throws {
        let f = try Fixture(); defer { f.remove() }
        f.store.value.handoffSkipConfirmation = true
        f.store.value.handoffApplicationBundleID = Self.qbit.bundleIdentifier!
        f.coordinator.submit([f.magnet], origin: .external)
        await f.coordinator.waitUntilIdle()
        #expect(f.coordinator.pending != nil, "the panel is shown")
        #expect(f.coordinator.pending?.origin == .external)
        #expect(f.system.actions.isEmpty, "nothing was handed off")
        // From inside the app the same preference does run at once (for contrast).
        f.coordinator.cancel()
        f.coordinator.submit([f.magnet], origin: .inApp)
        await f.coordinator.waitUntilIdle()
        #expect(f.system.actions.count == 1)
    }

    @Test func theSkipFlagDoesNotSendItemsToAnApplicationOtherThanTheStoredOne() async throws {
        let f = try Fixture(); defer { f.remove() }
        f.store.value.handoffSkipConfirmation = true
        f.store.value.handoffApplicationBundleID = "org.example.removed"
        f.coordinator.submit([f.magnet], origin: .inApp)
        await f.coordinator.waitUntilIdle()
        #expect(f.coordinator.pending != nil)
        #expect(f.system.actions.isEmpty)
    }

    @Test func requestsWaitInOrderBehindThePendingOne() async throws {
        let f = try Fixture(); defer { f.remove() }
        let second = HandoffItem.torrentFile(f.torrentFile)
        f.coordinator.submit([f.magnet, second], origin: .inApp)
        #expect(f.coordinator.pending?.item == f.magnet)
        #expect(f.coordinator.queuedCount == 1)
        f.coordinator.cancel()
        #expect(f.coordinator.pending?.item == second)
        #expect(f.coordinator.queuedCount == 0)
        let target = try #require(f.coordinator.pending?.candidates.first)
        _ = await f.coordinator.confirm(target: target, rememberChoice: false)
        #expect(f.coordinator.pending == nil)
    }

    @Test func confirmingATargetThatIsNotACandidateDoesNothing() async throws {
        let f = try Fixture(); defer { f.remove() }
        f.coordinator.submit([f.magnet], origin: .inApp)
        let stranger = HandoffTarget(bundleIdentifier: "org.example.stranger", displayName: "Stranger", applicationURL: URL(fileURLWithPath: "/Fixture/Stranger.app"),
                                     kind: .bitTorrentClient, method: .openDirectly)
        let result = await f.coordinator.confirm(target: stranger, rememberChoice: true)
        #expect(result == nil)
        #expect(f.system.actions.isEmpty)
        #expect(f.coordinator.pending != nil)
        #expect(f.store.value.handoffApplicationBundleID == nil, "nothing is remembered for it")
    }

    // MARK: A batch is what the panel showed

    private func otherMagnet(_ digit: Character) -> HandoffItem {
        .magnet(HandoffRecogniser.parseMagnet("magnet:?xt=urn:btih:" + String(repeating: digit, count: 40))!)
    }

    @Test func aRequestThatArrivesWhileThePanelIsOpenIsNotHandedOffByItsAnswer() async throws {
        let f = try Fixture(); defer { f.remove() }
        f.coordinator.submit([f.magnet], origin: .external)
        let shown = f.coordinator.pendingBatch.map(\.id)
        #expect(shown.count == 1)
        // Two more arrive while the panel is open.
        f.coordinator.submit([otherMagnet("a"), otherMagnet("b")], origin: .external)
        #expect(f.coordinator.pendingBatch.count == 3)
        f.system.clearCalls()
        let target = try #require(f.coordinator.pending?.candidates.first { $0.bundleIdentifier == Self.qbit.bundleIdentifier })
        _ = await f.coordinator.confirmBatch(target: target, rememberChoice: false, shown: shown)
        #expect(f.system.actions == [.open([URL(string: Self.magnetLink)!], applicationURL: Self.qbit.url)], "only the shown link went on")
        #expect(f.coordinator.pending != nil, "the next one waits for its own panel")
        #expect(f.coordinator.queuedCount == 1)
    }

    @Test func cancellingDropsOnlyWhatThePanelShowed() async throws {
        let f = try Fixture(); defer { f.remove() }
        f.coordinator.submit([f.magnet, otherMagnet("a")], origin: .external)
        let shown = f.coordinator.pendingBatch.map(\.id)
        #expect(shown.count == 2)
        f.coordinator.submit([otherMagnet("b")], origin: .external)
        f.coordinator.cancelBatch(shown: shown)
        #expect(f.system.actions.isEmpty)
        #expect(f.coordinator.waitingCount == 1, "the late arrival is still waiting")
        #expect(f.coordinator.pending != nil)
    }

    // MARK: Failures and the arrival hook

    @Test func aFailureIsReportedWithoutTheLink() async throws {
        let f = try Fixture(); defer { f.remove() }
        struct Boom: Error {}
        f.system.failure = Boom()
        let outcome = try await f.handOff(f.magnet, to: Self.qbit.bundleIdentifier!)
        guard case .failed(let error) = outcome else { Issue.record("\(outcome)"); return }
        #expect(!error.message.contains(Self.hash))
        #expect(error.detail == nil)
        #expect(f.coordinator.lastOutcome == outcome)
    }

    @Test func theArrivalHookRunsAfterASuccessfulHandOffOnly() async throws {
        let f = try Fixture(); defer { f.remove() }
        var seen: [(HandoffItem.Kind, HandoffTarget.Kind)] = []
        f.coordinator.didHandOff = { kind, target in seen.append((kind, target.kind)) }
        _ = try await f.handOff(f.share(), to: Self.cloud.bundleIdentifier!)
        #expect(seen.count == 1 && seen[0].0 == .shareLink && seen[0].1 == .cloudDrive)
        struct Boom: Error {}
        f.system.failure = Boom()
        _ = try await f.handOff(f.magnet, to: Self.qbit.bundleIdentifier!)
        #expect(seen.count == 1)
    }

    // MARK: Privacy

    @Test func noLinkHashNameOrCodeIsWrittenToThePreferencesFileOrAnywhereInTheStoreFolder() async throws {
        let f = try Fixture(); defer { f.remove() }
        let code = "Zq81"
        let secrets = [Self.hash, "tracker.example.invalid", "%E6%97%B6%E8%BD%A8", "时轨之门", Self.shareLink, "a1b2c3d4e5f6", code, "提取码"]
        // Magnet link with remember, a torrent file, a share link with its code: all handed off.
        f.coordinator.submit([f.magnet], origin: .inApp)
        _ = await f.coordinator.confirm(target: try #require(f.coordinator.pending?.candidates.first { $0.displayName == "qBittorrent" }), rememberChoice: true)
        f.coordinator.submit([.torrentFile(f.torrentFile), f.share(code: code)], origin: .inApp)
        await f.coordinator.waitUntilIdle()
        #expect(f.system.actions.count >= 1, "the stored choice ran the next hand-off, or it waits for confirmation")
        while let pending = f.coordinator.pending {
            _ = await f.coordinator.confirm(target: try #require(pending.preselected), rememberChoice: false)
        }
        #expect(f.system.actions.contains(.copy(Self.shareLink + "\n提取码：" + code)), "the code was really handed on")
        // Everything under the folder the preferences live in, however deep. (The hand-off code has no access to the media library or
        // the history; the preferences file is the one place it writes.)
        var blobs: [(String, Data)] = []
        let walker = try #require(FileManager.default.enumerator(at: f.folder, includingPropertiesForKeys: [.isRegularFileKey]))
        for case let url as URL in walker where (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
            // The fixture's own .torrent file is the input, not something the code wrote.
            if url.lastPathComponent == f.torrentFile.lastPathComponent { continue }
            blobs.append((url.lastPathComponent, try Data(contentsOf: url)))
        }
        #expect(blobs.contains { $0.0 == "preferences.json" })
        for (name, data) in blobs {
            for secret in secrets {
                #expect(data.range(of: Data(secret.utf8)) == nil, "\(secret) was found in \(name)")
            }
        }
    }
}
