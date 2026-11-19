import AppKit

/// These enums are the actual dispatcher inputs, not an inventory-only list.
/// Exhaustive switches in the frontend make missing handlers a compile error.
enum FlayerFrontendCatalogAction: String, CaseIterable {
    case preferredOpen, quickSearch, hideCursorWhilePlaying, subtitleBrowser, manualSubtitle, configManager, language
    case topmost, ignoreDefaultShortcuts, favoritesShowResume, trackpadGestures, osd, homepage, checkUpdates
    case desktopMode, windowSize, newInstance, share, liveBrowser, liveOpen, miniMode, translate, sceneBrowser, favorites, rememberPosition
    init?(catalogName: String) {
        guard catalogName.hasPrefix("frontend.") else { return nil }
        self.init(rawValue: String(catalogName.dropFirst(9)))
    }
}

enum FlayerFrontendRequestAction: String, CaseIterable {
    case openFile, openFolder, openURL, openLive, fullscreen, fullscreenStretch, playInfo, inspector, playlist, translate
    case onlineSubtitles, loadSubtitle, loadAudio, about, quit
}

enum FlayerPresentationOption: String {
    case seekbarShowsTime, seekbarShowsThumbnail, seekbarShowsMarkers, chromeAutoHide, fullscreenKeepsVideoClear
    case keepVideoInterfaceForAudio, separateWindowFramesForAudio, playlistWideThumbnails
    case quickSearchLeftPane, quickSearchRightPane, quickSearchPreview, quickSearchLargeItems
    @MainActor func toggle(_ ui: FlayerUIState) {
        switch self {
        case .seekbarShowsTime: ui.options.seekbarShowsTime.toggle()
        case .seekbarShowsThumbnail: ui.options.seekbarShowsThumbnail.toggle()
        case .seekbarShowsMarkers: ui.options.seekbarShowsMarkers.toggle()
        case .chromeAutoHide: ui.options.chromeAutoHide.toggle(); ui.noteActivity()
        case .fullscreenKeepsVideoClear: ui.options.fullscreenKeepsVideoClear.toggle()
        case .keepVideoInterfaceForAudio: ui.options.keepVideoInterfaceForAudio.toggle()
        case .separateWindowFramesForAudio: ui.options.separateWindowFramesForAudio.toggle()
        case .playlistWideThumbnails: ui.options.playlistWideThumbnails.toggle()
        case .quickSearchLeftPane: ui.options.quickSearchLeftPane.toggle()
        case .quickSearchRightPane: ui.options.quickSearchRightPane.toggle()
        case .quickSearchPreview: ui.options.quickSearchPreview.toggle()
        case .quickSearchLargeItems: ui.options.quickSearchLargeItems.toggle()
        }
    }
}

enum FlayerResponderEdit: String {
    case undo, cut, copy, paste, delete, selectAll
    var selector: Selector { NSSelectorFromString(rawValue + ":") }
}

enum FlayerLegacyPresentationRoute {
    case favorites, inspector(FlayerInspectorTab), scene(FlayerSceneSource), selectAll, invertSelection
    case playlistStyle(Int), clearThumbnailCache, option(FlayerPresentationOption), settings(FlayerSettingsPane), opacityCycle
    case window(FlayerWindowCommand), edit(FlayerResponderEdit), properties, hideInspector

    init?(key: String) {
        switch key {
        case "101_0_3_2": self = .favorites
        case "101_0_9_5": self = .inspector(.chapters)
        case "101_0_9_6_24": self = .scene(.time)
        case "101_0_9_6_25": self = .scene(.chapters)
        case "101_0_9_6_26": self = .scene(.subtitles)
        case "101_0_9_9_6_0", "111_0_9_0": self = .selectAll
        case "101_0_9_9_6_1", "111_0_9_1": self = .invertSelection
        case let k where k.hasPrefix("101_0_9_9_7_") || k.hasPrefix("111_0_10_"):
            guard let value = k.split(separator: "_").last.flatMap({ Int($0) }) else { return nil }
            switch value {
            case 0: self = .playlistStyle(0)
            case 1...6: self = .playlistStyle(value + 1)
            case 8: self = .clearThumbnailCache
            case 9: self = .option(.playlistWideThumbnails)
            default: return nil
            }
        case "101_0_9_21": self = .option(.seekbarShowsTime)
        case "101_0_9_22": self = .option(.seekbarShowsThumbnail)
        case "101_0_9_23": self = .option(.seekbarShowsMarkers)
        case "101_0_14_1_1", "101_0_14_2_1", "101_0_14_3_1", "101_0_14_3_2", "101_0_14_3_4", "101_0_14_13": self = .settings(.appearance)
        case "101_0_14_4_0": self = .opacityCycle
        case "101_0_14_7": self = .option(.chromeAutoHide)
        case "101_0_14_8": self = .option(.fullscreenKeepsVideoClear)
        case "101_0_14_10": self = .option(.keepVideoInterfaceForAudio)
        case "101_0_14_11": self = .option(.separateWindowFramesForAudio)
        case "101_0_19_0": self = .window(.minimize)
        case "101_0_19_1": self = .window(.toggleMini)
        case "101_0_19_2": self = .window(.videoScale(0.5))
        case "101_0_19_3": self = .window(.videoScale(1))
        case "101_0_19_4": self = .window(.videoScale(1.5))
        case "101_0_19_5": self = .window(.videoScale(2))
        case "101_0_19_6": self = .window(.maximize)
        case "101_0_19_7": self = .window(.borderlessFit)
        case "101_0_19_8": self = .window(.customSize)
        case "101_0_19_9", "101_0_19_24": self = .window(.promptCustomSize)
        case "101_0_19_11": self = .window(.toggleMaximize)
        case "101_0_19_12": self = .window(.maximizeCoveringMenuBar)
        case "101_0_19_14", "101_0_19_16": self = .window(.fullscreen(stretch: false))
        case "101_0_19_15": self = .window(.fullscreen(stretch: true))
        case "101_0_19_20": self = .window(.resizeStep(1.1))
        case "101_0_19_21": self = .window(.resizeStep(1 / 1.1))
        case "101_0_19_22_0": self = .window(.move(dx: -20, dy: 0))
        case "101_0_19_22_1": self = .window(.move(dx: 20, dy: 0))
        case "101_0_19_22_2": self = .window(.move(dx: 0, dy: 20))
        case "101_0_19_22_3": self = .window(.move(dx: 0, dy: -20))
        case "101_0_19_22_5": self = .window(.center)
        case "101_0_19_22_6": self = .window(.corner(0))
        case "101_0_19_22_7": self = .window(.corner(1))
        case "101_0_19_22_8": self = .window(.corner(2))
        case "101_0_19_22_9": self = .window(.corner(3))
        case "102_0_0": self = .edit(.undo)
        case "102_0_2": self = .edit(.cut)
        case "102_0_3": self = .edit(.copy)
        case "102_0_4": self = .edit(.paste)
        case "102_0_5": self = .edit(.delete)
        case "102_0_7": self = .edit(.selectAll)
        case "111_0_13": self = .properties
        case "111_0_17": self = .hideInspector
        case "450_0_0": self = .option(.quickSearchLeftPane)
        case "450_0_2": self = .option(.quickSearchRightPane)
        case "450_0_4": self = .option(.quickSearchPreview)
        case "450_0_5": self = .option(.quickSearchLargeItems)
        default: return nil
        }
    }

    var targetName: String {
        switch self {
        case .favorites: return "overlay.favorites"
        case .inspector(let tab): return "inspector." + tab.rawValue
        case .scene(let source): return "overlay.sceneBrowser." + source.rawValue
        case .selectAll: return "playlist.selectAll"
        case .invertSelection: return "playlist.invertSelection"
        case .playlistStyle(let value): return "playlist.style." + String(value)
        case .clearThumbnailCache: return "playlist.clearThumbnailCache"
        case .option(let value): return "option." + value.rawValue
        case .settings(let value): return "settings." + value.rawValue
        case .opacityCycle: return "option.windowOpacity"
        case .window(let command): return "window." + String(describing: command)
        case .edit(let value): return "responder." + value.rawValue
        case .properties: return "overlay.properties"
        case .hideInspector: return "inspector.hide"
        }
    }
}

enum FlayerUIHandlerRoute {
    case catalog(FlayerFrontendCatalogAction), legacy(FlayerLegacyPresentationRoute), request(FlayerFrontendRequestAction)
    case settings(FlayerSettingsPane), input(CommandInputPurpose)

    @MainActor static func resolve(_ record: CommandCatalog.Record) -> Self? {
        guard let action = record.action else { return nil }
        switch action.name {
        case "requestPresentation": return record.sourceKey.flatMap(FlayerLegacyPresentationRoute.init).map(Self.legacy)
        case "requestSettings": return action.parameter.flatMap(FlayerSettingsPane.init).map(Self.settings)
        case "input": return action.parameter.flatMap(CommandInputPurpose.init).map(Self.input)
        case "requestUI":
            if let purpose = CommandCatalogRuntime.inputPurpose(forFrontend: action.parameter) { return .input(purpose) }
            return action.parameter.flatMap(FlayerFrontendRequestAction.init).map(Self.request)
        default:
            guard let kind = FlayerFrontendCatalogAction(catalogName: action.name) else { return nil }
            let p = action.parameter ?? ""
            switch kind {
            case .preferredOpen: guard FlayerPreferredOpen(rawValue: p) != nil else { return nil }
            case .quickSearch: guard FlayerQuickSearchScope(rawValue: p) != nil else { return nil }
            case .topmost: guard p == "toggle" || FlayerTopmostMode(rawValue: p) != nil else { return nil }
            case .sceneBrowser: guard FlayerSceneSource(rawValue: p) != nil else { return nil }
            case .osd: guard ["osdInfo", "playbackInfo", "briefInfo"].contains(p) else { return nil }
            case .windowSize:
                let dimensions = p.split(separator: "x").compactMap { Double($0) }
                guard dimensions.count == 2, dimensions.allSatisfy({ $0.isFinite && $0 > 0 }) else { return nil }
            default: break
            }
            return .catalog(kind)
        }
    }
    var targetName: String {
        switch self {
        case .catalog(let value): return "frontend." + value.rawValue
        case .legacy(let route): return route.targetName
        case .request(let value): return "request." + value.rawValue
        case .settings(let value): return "settings." + value.rawValue
        case .input(let value): return "input." + value.rawValue
        }
    }
}
