import Foundation
import AppKit
import Testing
@testable import Flayer

@MainActor
final class CatalogFixtureController: FlayerPlayerControlling {
    let model = FlayerPlayerModel()
    let videoView = NSView()
    let events = AsyncStream<FlayerEvent> { $0.finish() }
    var trace: [String] = []
    var recursivePerformCalls = 0
    var performedCommands: [FlayerCommandID] = []
    var seekTargets: [FlayerSeekTarget] = []
    var requests: [FlayerOpenRequest] = []
    var lastVideo = FlayerVideoAdjustments()
    var lastAudio = FlayerAudioSettings()
    init() {
        model.media = .init(title: "Fixture", engine: .mpv, renderer: "Test")
        model.phase = .playing; model.position = 1; model.duration = 120
        model.abLoop = .init(start: 0.5, end: 2)
        var caps = FlayerCapabilities()
        caps.canSeek = true; caps.canStepFrame = true; caps.canChangeRate = true; caps.canSnapshot = true
        caps.supportsAudioFilters = true; caps.supportsVideoFilters = true; caps.supportsSubtitleStyleOverride = true
        model.capabilities = caps
        for kind in FlayerTrackKind.allCases {
            for id in ["1", "2"] { model.tracks.append(.init(id: .init(kind: kind, raw: id), title: "Fixture")) }
            model.selectedTracks[kind] = .init(kind: kind, raw: "1")
        }
    }
    func open(_ request: FlayerOpenRequest) async throws { trace.append("open"); requests.append(request) }
    func cancelOpen() { trace.append("cancelOpen") }
    func close() { trace.append("close") }
    func play() { trace.append("play") }
    func pause() { trace.append("pause") }
    func togglePlayPause() { trace.append("toggle") }
    func stop() { trace.append("stop") }
    func seek(_ target: FlayerSeekTarget) { trace.append("seek"); seekTargets.append(target); if case .absolute(let value) = target { model.position = value } }
    func setRate(_ rate: Double) { trace.append("rate"); model.rate = rate }
    func setVolume(_ volume: Double) { trace.append("volume"); model.volume = volume }
    func setMuted(_ muted: Bool) { trace.append("muted"); model.isMuted = muted }
    func setABLoop(_ loop: FlayerABLoop) { trace.append("loop"); model.abLoop = loop }
    func select(track: FlayerTrackID?, kind: FlayerTrackKind) { trace.append("select"); model.selectedTracks[kind] = track }
    func selectSecondarySubtitle(_ track: FlayerTrackID?) { trace.append("secondary"); model.secondarySubtitle = track }
    func addExternalTrack(_ url: URL, kind: FlayerTrackKind) async throws { trace.append("external") }
    func setSubtitleDelay(_ seconds: Double) { trace.append("subDelay"); model.subtitleDelay = seconds }
    func setAudioDelay(_ seconds: Double) { trace.append("audioDelay"); model.audioDelay = seconds }
    func setSubtitleStyle(_ style: FlayerSubtitleStyle) { trace.append("style"); model.subtitleStyle = style }
    func setVideoAdjustments(_ adjustments: FlayerVideoAdjustments) { trace.append("video"); lastVideo = adjustments }
    func setShaderPreset(_ preset: FlayerShaderPreset?) { trace.append("shader") }
    func setAudioSettings(_ settings: FlayerAudioSettings) { trace.append("audio"); lastAudio = settings }
    func switchEngine(_ engine: FlayerEngineKind) async throws { trace.append("engine"); model.engine = engine }
    func selectLiveVariant(_ id: String) async throws { trace.append("liveVariant") }
    func selectLiveLine(_ id: String) async throws { trace.append("liveLine") }
    func danmakuStream() -> AsyncStream<FlayerDanmakuItem>? { nil }
    func snapshot(_ options: FlayerSnapshotOptions) async throws -> URL { trace.append("snapshot"); return URL(fileURLWithPath: "/unused-fixture.png") }
    func thumbnail(at seconds: Double, maxPixelWidth: Int) async -> CGImage? { nil }
    func addBookmark(title: String?) { trace.append("bookmark") }
    func removeBookmark(_ id: UUID) { trace.append("removeBookmark") }
    func perform(_ command: FlayerCommandID) { recursivePerformCalls += 1; performedCommands.append(command) }
    func state(of command: FlayerCommandID) -> FlayerCommandState { .init() }
}

@Suite("Evidence-backed command catalog", .serialized)
@MainActor
struct CommandCatalogTests {
    @Test func allOriginalLeavesHaveStableUniqueIDsAndResourceMenus() throws {
        let catalog = try CommandCatalog()
        #expect(catalog.originalLeafCount == 776)
        #expect(catalog.entries.count >= 776)
        #expect(Set(catalog.entries.map(\.id)).count == catalog.entries.count)
        #expect(catalog.records.filter { $0.sourceKey != nil }.allSatisfy { $0.id == "flayer.menu." + $0.sourceKey! })
        func collect(_ nodes: [CommandMenuNode]) -> [FlayerCommandID] {
            nodes.flatMap { node in node.commandID.map { [$0] } ?? collect(node.children) }
        }
        let reachable = catalog.resources.flatMap { collect(catalog.menuTree(resource: $0)) }
        #expect(reachable.count == 776)
        #expect(Set(reachable) == Set(catalog.records.filter { $0.sourceKey != nil }.map { FlayerCommandID(rawValue: $0.id) }))
        #expect(catalog.records.allSatisfy { !$0.evidence.isEmpty })
    }

    @Test func menuLeafCountEqualsCatalogIncludingDisabledPlannedCommands() throws {
        let catalog = try CommandCatalog(), controller = CatalogFixtureController()
        let runtime = CommandCatalogRuntime(controller: controller, catalog: catalog)
        let menu = CommandCatalogMenuBuilder.makeMenu(catalog: catalog, runtime: runtime)
        func ids(_ menu: NSMenu) -> [String] {
            menu.items.flatMap { item in item.submenu.map(ids) ?? ((item.representedObject as? String).map { [$0] } ?? []) }
        }
        #expect(ids(menu).count == catalog.entries.count)
        #expect(Set(ids(menu)) == Set(catalog.records.map(\.id)))
        let unavailable = catalog.records.first { $0.availability == "notApplicable" }!
        #expect(runtime.state(of: .init(rawValue: unavailable.id))?.isEnabled == false)
        #expect(runtime.state(of: .init(rawValue: unavailable.id))?.disabledReason?.isEmpty == false)
    }

    @Test func dispatchesEveryMappedActionWithoutPerformRecursion() async throws {
        let catalog = try CommandCatalog()
        var dispatched = 0
        for record in catalog.records where record.action != nil {
            // Concrete service mutations and typed input paths have their own
            // real queue/file/native acceptance below; this fixture covers the
            // original player protocol routing only.
            // Area actions (video./audio./subtitle./system.) need their coordinator services and are
            // covered by CommandCatalogAreaNativeTests / CommandCatalogAreaTests.
            if ["video.", "audio.", "subtitle.", "system."].contains(where: record.action!.name.hasPrefix) { continue }
            if record.action!.name.hasPrefix("playlist") || ["input", "chapterLoop", "shaderOff", "advancedDeinterlace", "engineAutomatic", "keyframePrevious", "keyframeNext", "subtitlePrevious", "subtitleNext", "subtitleCurrent", "recordStop", "recordCancel", "captureFormat", "skipToggle"].contains(record.action!.name) { continue }
            let c = CatalogFixtureController()
            let runtime = CommandCatalogRuntime(controller: c, catalog: catalog)
            runtime.interactionHandler = { _ in c.trace.append("interaction"); return true }
            let command = FlayerCommandID(rawValue: record.id)
            #expect(runtime.state(of: command)?.isEnabled == true, "Mapped action should be reachable with all fixture capabilities: \(record.id)")
            #expect(runtime.perform(command))
            _ = await wait { !c.trace.isEmpty }
            #expect(!c.trace.isEmpty, "Mapped action has no typed dispatch: \(record.id)")
            #expect(c.recursivePerformCalls == 0)
            #expect(runtime.lastError == nil)
            runtime.shutdown()
            dispatched += 1
        }
        #expect(dispatched >= 150)
    }

    @Test func deltasPreserveAuthoritativeSettingsAndClampBounds() throws {
        let c = CatalogFixtureController(), catalog = try CommandCatalog()
        var current = FlayerVideoAdjustments()
        current.rotationDegrees = 90; current.saturation = 17; current.brightness = 99.5
        var audio = FlayerAudioSettings(); audio.equalizerGains[5] = 3
        let runtime = CommandCatalogRuntime(controller: c, catalog: catalog, readVideoAdjustments: { current }, readAudioSettings: { audio })
        runtime.perform(.init(rawValue: "flayer.menu.101_0_11_18"))
        #expect(c.lastVideo.brightness == 100)
        #expect(c.lastVideo.rotationDegrees == 90 && c.lastVideo.saturation == 17)
        runtime.perform(.init(rawValue: "flayer.menu.101_0_12_18_0"))
        #expect(c.lastAudio.normalize)
        #expect(c.lastAudio.equalizerGains[5] == 3)
        #expect(!runtime.perform(.init(rawValue: "unknown.command")))
    }
    @Test func disabledCapabilitiesCannotTriggerWorkAndAliasesPreserveIdentity() throws {
        let c = CatalogFixtureController(), catalog = try CommandCatalog()
        c.model.capabilities.canSeek = false
        let runtime = CommandCatalogRuntime(controller: c, catalog: catalog)
        let seek = FlayerCommandID(rawValue: "ID_SEEK_FORWARD")
        #expect(runtime.state(of: seek)?.isEnabled == false)
        #expect(runtime.perform(seek))
        #expect(c.trace.isEmpty)
        #expect(runtime.lastError?.message.contains("不可定位") == true)
        let alias = catalog.record(for: .init(rawValue: "ID_PLAY_PAUSE"))
        #expect(alias?.sourceKey == "101_0_9_0")
        runtime.perform(.init(rawValue: "ID_PLAY_PAUSE"))
        #expect(c.trace == ["toggle"])
        c.model.media = nil
        #expect(runtime.state(of: .init(rawValue: "flayer.menu.101_0_12_10"))?.isEnabled == false)
        #expect(runtime.state(of: .init(rawValue: "flayer.menu.101_0_23"))?.isEnabled == false)
    }
    @Test func unsupportedModesIncompleteLoopsAndRejectedInteractionsAreHonest() throws {
        let c = CatalogFixtureController(), catalog = try CommandCatalog()
        let runtime = CommandCatalogRuntime(controller: c, catalog: catalog)
        for id in ["flayer.menu.101_0_11_7_1", "flayer.menu.101_0_11_1_0"] {
            #expect(runtime.state(of: .init(rawValue: id))?.isEnabled == false)
            runtime.perform(.init(rawValue: id)); #expect(c.trace.isEmpty)
        }
        c.model.abLoop = .init(start: 1, end: nil)
        #expect(runtime.state(of: .init(rawValue: "flayer.menu.101_0_9_10_14"))?.isEnabled == false)
        c.model.engine = .avfoundation
        #expect(runtime.state(of: .init(rawValue: "flayer.menu.101_0_10_10_1"))?.isEnabled == false)
        #expect(runtime.state(of: .init(rawValue: "flayer.menu.101_0_12_17_1"))?.isEnabled == false)
        runtime.interactionHandler = { _ in false }
        runtime.perform(.init(rawValue: "flayer.menu.101_0_0"))
        #expect(runtime.lastError?.message.contains("尚未接入") == true)
    }
}
