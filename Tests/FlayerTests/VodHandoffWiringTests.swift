import Foundation
import Testing
@testable import Flayer

/// Exercise the recogniser, queue, recorded actions and the settings used by the controls.
@Suite("Follow-up hand-off and settings wiring", .serialized)
@MainActor
struct VodHandoffWiringTests {
    @Test func aCodeBelongsOnlyToTheLinkBeforeIt() {
        let first = HandoffCoordinatorTests.shareLink, second = first + "z"
        for separator in ["\n", "\r\n", " "] {
            let split = HandoffRecogniser.split(text: first + separator + second + " 提取码：B123", cloudAvailable: true)
            #expect(split.items.compactMap { HandoffCoordinator.pasteboardText($0) } == [first, second + "\n提取码：B123"])
            #expect(split.rest.isEmpty)
        }
        let note = "星环战记 提取码：C123"
        let withNote = HandoffRecogniser.split(text: first + "\n" + note, cloudAvailable: true)
        #expect(withNote.items.compactMap { HandoffCoordinator.pasteboardText($0) } == [first])
        #expect(withNote.rest == note)
        let codeOnly = HandoffRecogniser.split(text: first + "\r\n提取码：A123", cloudAvailable: true)
        #expect(codeOnly.items.compactMap { HandoffCoordinator.pasteboardText($0) } == [first + "\n提取码：A123"])
        #expect(codeOnly.rest.isEmpty)
    }

    @Test func rememberedCopyAndOpenUsesOnePasteForMixedLinksAndStopsAtExternal() async throws {
        let f = try HandoffCoordinatorTests.Fixture(cloudInMagnetList: false)
        defer { f.remove() }
        f.store.value.handoffSkipConfirmation = true
        f.store.value.handoffApplicationBundleID = HandoffCoordinatorTests.cloud.bundleIdentifier
        let items = [f.magnet, f.share(code: "A123")]
        let expected = HandoffCoordinatorTests.magnetLink + "\n" + HandoffCoordinatorTests.shareLink + "\n提取码：A123"
        f.coordinator.submit(items, origin: .inApp)
        f.coordinator.submit([f.share(code: nil)], origin: .external)
        await f.coordinator.waitUntilIdle()
        #expect(f.system.actions == [.copy(expected), .openApplication(HandoffCoordinatorTests.cloud.url)])
        #expect(f.coordinator.pending?.origin == .external)
    }

    @Test func theInstructionClaimsACodeOnlyWhenCopied() async throws {
        let f = try HandoffCoordinatorTests.Fixture()
        defer { f.remove() }
        let target = try #require(HandoffCoordinatorTests.cloud.bundleIdentifier)
        try await FlayerL10n.$override.withValue(.zhHans) {
            for code in [nil, "A123"] as [String?] {
                let outcome = try await f.handOff(f.share(code: code), to: target)
                guard case .handedOff(_, let instruction) = outcome else { Issue.record("No hand-off"); return }
                #expect(instruction.contains("提取码") == (code != nil))
                let expected = HandoffCoordinatorTests.shareLink + (code.map { "\n提取码：" + $0 } ?? "")
                #expect(f.system.actions == [.copy(expected), .openApplication(HandoffCoordinatorTests.cloud.url)])
            }
        }
    }

    @Test func anExternalConfirmationCannotChangeTheInAppPreference() async throws {
        for batch in [false, true] {
            let f = try HandoffCoordinatorTests.Fixture()
            defer { f.remove() }
            f.coordinator.submit(batch ? [f.share(), f.share(code: nil)] : [f.share()], origin: .external)
            let request = try #require(f.coordinator.pending)
            let target = try #require(request.preselected)
            let before = f.store.value.handoffApplicationBundleID
            if batch {
                await f.coordinator.confirmBatch(target: target, rememberChoice: true)
            } else {
                await f.coordinator.confirm(target: target, rememberChoice: true)
            }
            #expect(f.coordinator.outcome(for: request.id) != nil)
            #expect(f.store.value.handoffApplicationBundleID == before)
            #expect(!f.store.value.handoffSkipConfirmation)
        }
    }

    @Test func choosingOnlyACloudFolderShowsTheRecordedReminderChoice() throws {
        let f = try HandoffArrivalWatcherTests.Setup()
        defer { f.remove() }
        let folder = DriveFolderRef(source: .remote(driveID: "fixture-drive"),
                                    url: URL(string: "fixture-drive://root/downloads")!, itemID: "f1")
        f.watcher.setCloudFolder(folder)
        for enabled in [true, false] {
            f.watcher.setReminds(enabled)
            let p = f.store.value
            #expect(p.handoffCloudWatchFolder != nil && p.handoffLocalWatchFolder == nil)
            #expect(p.handoffRemindsWhenDownloaded == enabled)
            #expect(HandoffSettingsSection.canRemind(folderPath: p.handoffLocalWatchFolder, cloudFolder: p.handoffCloudWatchFolder))
            let shown = HandoffSettingsSection.shownReminds(stored: p.handoffRemindsWhenDownloaded,
                                                            folderPath: p.handoffLocalWatchFolder,
                                                            cloudFolder: p.handoffCloudWatchFolder)
            #expect(shown == enabled)
        }
    }

    @Test(arguments: FlayerL10n.Language.allCases)
    func theGlobalAnime4KHintNamesTheEnginePane(_ language: FlayerL10n.Language) throws {
        try FlayerL10n.$override.withValue(language) {
            let help = try #require(VodFeatureSettingsRules.rows.first { $0.id == .vod(.anime4K) }?.help)
            #expect(help.contains(FlayerSettingsPane.engine.title))
        }
    }

    @Test func missingShaderRecoveryOpensTheEnginePane() throws {
        let f = try HandoffCoordinatorTests.Fixture()
        defer { f.remove() }
        do {
            _ = try MPVShaderLibrary.resolve("missingFixture", userRoot: f.folder)
            Issue.record("Expected a missing shader")
        } catch let error as FlayerError {
            #expect(error.category == .fileNotFound)
            #expect(error.recoveries == [.openSettings(.engine)])
        }
    }
}
