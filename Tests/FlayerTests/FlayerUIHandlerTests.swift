import AppKit
import Foundation
import Testing
@testable import Flayer

/// Pure handler coverage for T2 step 1. These tests do not open a window or mark
/// UI commands as accepted: packaged UI state read-back is the separate step 2.
@Suite("Typed frontend handler coverage")
@MainActor struct FlayerUIHandlerTests {
    @Test func everyInterfaceCommandIDResolvesAnActualExhaustiveDispatcher() throws {
        let catalog = try CommandCatalog()
        let records = catalog.records.filter { record in
            guard let action = record.action else { return false }
            return action.name.hasPrefix("frontend.") || ["requestPresentation","requestUI","requestSettings","input"].contains(action.name)
        }
        // 229 at the first GUI plan; 以视频皮肤启动 (101_0_14_9) is notApplicable since 2026-11-05.
        #expect(records.count == 228)
        #expect(Set(records.map(\.id)).count == records.count)
        var counts: [String:Int] = [:]
        var evidence: [[String:Any]] = []
        for record in records {
            let route = try #require(FlayerUIHandlerRoute.resolve(record), "No frontend handler for \(record.id)")
            #expect(!route.targetName.isEmpty, "\(record.id) has no concrete target")
            evidence.append(["commandID":record.id,"action":record.action!.name,
                "parameter":record.action?.parameter as Any? ?? NSNull(),"handlerTarget":route.targetName,
                "handlerResolved":true,"guiAccepted":false])
            counts[record.action!.name, default:0] += 1
            if record.action?.name == "requestPresentation" {
                guard case .legacy = route else { Issue.record("Wrong legacy route: \(record.id)"); continue }
            }
            if record.action?.name == "input" {
                guard case .input(let purpose) = route else { Issue.record("Wrong input route: \(record.id)"); continue }
                #expect(purpose.rawValue == record.action?.parameter)
            }
            if record.action?.name == "requestSettings" {
                guard case .settings(let pane) = route else { Issue.record("Wrong settings route: \(record.id)"); continue }
                #expect(pane.rawValue == record.action?.parameter)
            }
        }
        #expect(counts["requestPresentation"] == 80, "81 before 以视频皮肤启动 became notApplicable")
        #expect(counts["input"] == 48)
        #expect(counts["requestSettings"] == 27)
        #expect(counts["requestUI"] == 24)
        #expect(counts.filter { $0.key.hasPrefix("frontend.") }.values.reduce(0,+) == 49)
        if let path=ProcessInfo.processInfo.environment["FLAYER_UI_HANDLER_EVIDENCE"] {
            #expect(path.hasPrefix("/"))
            let file=URL(fileURLWithPath:path)
            try JSONSerialization.data(withJSONObject:["scope":"T2 step 1 typed handler coverage; GUI acceptance remains separate", "commands":evidence],options:[.sortedKeys,.prettyPrinted]).write(to:file,options:.withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:file.path)
        }
    }

    @Test func originalWindowParametersAndResponderRoutesRemainExact() throws {
        for (key, scale) in [("101_0_19_2",0.5),("101_0_19_3",1.0),("101_0_19_4",1.5),("101_0_19_5",2.0)] {
            guard case .window(.videoScale(let actual)) = try #require(FlayerLegacyPresentationRoute(key:key)) else { Issue.record("Wrong scale route: \(key)");continue }
            #expect(actual == scale)
        }
        for (key, stretch) in [("101_0_19_14",false),("101_0_19_15",true),("101_0_19_16",false)] {
            guard case .window(.fullscreen(let actual)) = try #require(FlayerLegacyPresentationRoute(key:key)) else { Issue.record("Wrong fullscreen route: \(key)");continue }
            #expect(actual == stretch)
        }
        for (key, direction) in [("101_0_19_22_0",(-20.0,0.0)),("101_0_19_22_1",(20.0,0.0)),("101_0_19_22_2",(0.0,20.0)),("101_0_19_22_3",(0.0,-20.0))] {
            guard case .window(.move(let dx,let dy)) = try #require(FlayerLegacyPresentationRoute(key:key)) else { Issue.record("Wrong move route: \(key)");continue }
            #expect(Double(dx) == direction.0 && Double(dy) == direction.1)
        }
        for (key, selector) in [("102_0_0","undo:"),("102_0_2","cut:"),("102_0_3","copy:"),("102_0_4","paste:"),("102_0_5","delete:"),("102_0_7","selectAll:")] {
            guard case .edit(let edit) = try #require(FlayerLegacyPresentationRoute(key:key)) else { Issue.record("Wrong responder route: \(key)");continue }
            #expect(NSStringFromSelector(edit.selector) == selector)
        }
        for prefix in ["101_0_9_9_7_","111_0_10_"] {
            for index in 0...6 {
                guard case .playlistStyle(let style) = try #require(FlayerLegacyPresentationRoute(key:prefix+String(index))) else { Issue.record("Wrong playlist style route");continue }
                #expect(style == (index == 0 ? 0:index+1))
            }
        }
        #expect(FlayerLegacyPresentationRoute(key:"111_0_10_999") == nil)
        #expect(FlayerLegacyPresentationRoute(key:"unknown") == nil)
    }

    @Test func parameterKindsMatchRuntimeInputAndSettingsTargets() throws {
        let catalog = try CommandCatalog()
        for (id, purpose) in [("flayer.menu.101_0_1_0",CommandInputPurpose.openFiles),("flayer.menu.101_0_1_2",.openFolder),
            ("flayer.menu.101_0_10_0_2",.loadSecondarySubtitle),("flayer.subtitle.retime",.subtitleTiming),("flayer.timeline.open",.mergeTimeline)] {
            let record=try #require(catalog.record(for:.init(rawValue:id)))
            guard case .input(let actual) = try #require(FlayerUIHandlerRoute.resolve(record)) else { Issue.record("Wrong input target: \(id)");continue }
            #expect(actual == purpose)
        }
        for name in ["openFile","openFolder","openURL","loadSubtitle","loadSecondarySubtitle","loadAudio"] {
            #expect(CommandCatalogRuntime.inputPurpose(forFrontend:name) != nil)
        }
        #expect(CommandCatalogRuntime.inputPurpose(forFrontend:"quit") == nil)
        #expect(FlayerFrontendRequestAction(rawValue:"invalid") == nil)
        #expect(FlayerFrontendCatalogAction(catalogName:"video.resize") == nil)
    }

    @Test func telemetryOverlayTokensContainNoAssociatedPathsOrText() {
        let privateURL=URL(fileURLWithPath:"/a/private/media-name.mkv")
        #expect(FlayerUITestSupport.overlayName(.properties(privateURL)) == "properties")
        for scope in FlayerQuickSearchScope.allCases {
            #expect(FlayerUITestSupport.overlayName(.quickSearch(scope)) == "quickSearch."+scope.rawValue)
        }
        #expect(FlayerUITestSupport.overlayName(.sceneBrowser(.subtitles)) == "sceneBrowser.subtitles")
        #expect(FlayerUITestSupport.overlayName(.translate) == "translate")
    }
}
