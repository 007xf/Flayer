import AppKit
import SwiftUI

/// Only descriptions are static: every surface resolves its strings after the renderer chooses a language.
enum VodSettingsSample: String, CaseIterable, Sendable {
    case off = "settings-vod-master-off"
    case featuresOff = "settings-vod-features-off"
    case all = "settings-vod-all-on"
    case narrow = "settings-vod-all-on-narrow"
    case history = "settings-vod-history-off"
    case denied = "settings-vod-follow-notify-denied"
    case signedOut = "settings-vod-pansou-signed-out"
    case invalid = "settings-vod-pansou-error"
    case timeout = "settings-vod-pansou-timeout"
    case notRequired = "settings-vod-pansou-not-required"
    case saveError = "settings-vod-save-error"
    case local = "settings-vod-local-phase-a"
    case rules = "panel-vod-hls-rules"
    case empty = "panel-vod-hls-rules-empty"
    case add = "panel-vod-hls-rules-add-invalid"
    case readError = "panel-vod-hls-rules-error"

    var size: CGSize {
        switch self {
        case .off: return CGSize(width: 860, height: 620)
        case .featuresOff: return CGSize(width: 860, height: 3200)
        case .all: return CGSize(width: 860, height: 4200)
        case .narrow: return CGSize(width: 720, height: 4600)
        case .history: return CGSize(width: 860, height: 1500)
        case .denied: return CGSize(width: 860, height: 900)
        case .signedOut: return CGSize(width: 860, height: 900)
        case .invalid: return CGSize(width: 860, height: 900)
        case .timeout: return CGSize(width: 860, height: 900)
        case .notRequired: return CGSize(width: 860, height: 900)
        case .saveError: return CGSize(width: 860, height: 1600)
        case .local: return CGSize(width: 860, height: 900)
        case .rules: return CGSize(width: FlayerMetrics.vodHLSRulesSheetWidth, height: 560)
        case .empty: return CGSize(width: FlayerMetrics.vodHLSRulesSheetWidth, height: FlayerMetrics.vodHLSRulesSheetHeight(ruleCount: 0))
        case .add: return CGSize(width: 520, height: 640)
        case .readError: return CGSize(width: 520, height: 420)
        }
    }

    /// These are capture viewports, not the real settings or sheet window sizes.
    func captureSize(textSize: FlayerTextSize?) -> CGSize {
        guard textSize == .largest else { return size }
        if isPanel { return CGSize(width: size.width, height: size.height + 240) }
        if self == .all || self == .featuresOff { return CGSize(width: size.width, height: size.height + 850) }
        if self == .saveError { return CGSize(width: size.width, height: size.height + 400) }
        return size
    }

    var note: String {
        switch self {
        case .off: return "Master off; only the master, the editable three-source manager and privacy remain."
        case .featuresOff: return "All ten sections from the master switch through privacy; parents off, thresholds and page limit still present, recommendation offered."
        case .all: return "All choices on, 720p and no bitrate floor, eight pages, six-hour check, allowed notifications, two rules, imported markers, PanSou session and six offline episodes."
        case .narrow: return "Same fixture as all-on, at the minimum settings width."
        case .history: return "Playback in ephemeral history mode; three warnings and midroll export exclusion."
        case .denied: return "Follow enabled, system permission denied; the app's switch stays on."
        case .signedOut: return "Tested service requires sign-in. An example username is supplied."
        case .invalid: return "Unsaved invalid endpoint draft; warning outline and message."
        case .timeout: return "Saved endpoint; last connection attempt timed out."
        case .notRequired: return "Tested service without authentication; both the test result and the status are shown."
        case .saveError: return "The top save error banner and the inline warning under the first Search toggle share one viewport."
        case .local: return "Legacy surface ID only. Q2 made local choices durable; no temporary-choice note. Online enrichment is missing its prerequisite."
        case .rules: return "Two origins, 30 seconds and 5%; the first rule has twelve exact paths."
        case .empty: return "No origins and playback history disabled."
        case .add: return "Duplicate origin in the second step with two unsaved example paths."
        case .readError: return "Could not read rules; retry available."
        }
    }

    var isPanel: Bool { rawValue.hasPrefix("panel-") }

    @MainActor func panelFixture(height: CGFloat? = nil) -> VodHLSRulesFixture {
        var page = VodHLSRulesFixture(height: height ?? size.height)
        switch self {
        case .empty: page.persistent = false
        case .readError: page.readError = true
        case .rules, .add:
            let paths = Set((1...12).map { String(format: "/ad/%04d.ts", $0) })
            let address = "https://cdn-a.example.com"
            page.rules = [
                try! VodHLSRules(authorizedOrigin: URL(string: address)!, honorTimedCuePairs: true, exactAdSegmentPaths: paths),
                try! VodHLSRules(authorizedOrigin: URL(string: "https://cdn-b.example.com:8443")!, honorTimedCuePairs: true),
            ]
            if self == .add {
                page.adding = true
                page.address = address
                page.paths = "/ad/0001.ts\n/ad/0002.ts"
                page.failure = .duplicate
            }
        default: break
        }
        return page
    }

    @MainActor func settingsFixture() -> VodSettingsFixture {
        var p = FlayerPreferences()
        p.vodEnabled = self != .off
        let full = self == .all || self == .narrow
        if full || self == .history || self == .denied {
            for item in VodFeature.allCases where item != .bossKey { p.setVodOptIn(item, to: true) }
            for item in FlayerLocalFeature.allCases { p.setLocalFeature(item, to: true) }
            p.vodSupply.options.minimumHeight = 720
            p.vodSupply.options.minimumBitrate = 0
            p.vodSupply.options.maxPages = 8
            p.persistHistory = true
            p.onlinePosterMatching = true
            p.cinema.showOfflineVolumeTitles = true
            p.cinema.autoRefreshOnOpen = true
            p.cinema.preferLocalSourceOverRemote = true
            p.cinema.showSourceShelves = true
            p.cinema.onlineEnrichment = true
        }
        var data = VodSettingsFixture(preferences: p)
        let endpoint = "https://pansou.example.com"
        if full || self == .history || self == .denied {
            data.notifications = true
            data.authorization = .authorized
            data.interval = 6
            data.ruleCount = 2
            data.transferMessage = FL("新增 \(3) 部，替换 \(1) 部，未变 \(5) 部。")
            data.panSou = VodPanSouSettingsFixture(saved: endpoint,
                                                   authState: .signedIn(expiresAt: Date(timeIntervalSince1970: 1_797_840_000)))
            data.offline = (3_200_000_000, 6)
        }
        switch self {
        case .history:
            data.preferences.persistHistory = false
            data.persistent = false
            data.preferences.setVodOptIn(.midrollSkips, to: false)
            data.transferMessage = nil
            data.initialAnchor = .playback
        case .denied:
            data.authorization = .denied
            data.initialAnchor = .follow
        case .signedOut, .invalid, .timeout, .notRequired:
            data.preferences.setVodOptIn(.panSou, to: true)
            data.initialAnchor = .panSou
            switch self {
            case .signedOut:
                data.panSou = VodPanSouSettingsFixture(saved: endpoint, authenticatedService: true, tested: true,
                                                       authState: .signedOut, username: "example")
            case .invalid:
                data.panSou = VodPanSouSettingsFixture(draft: "http://pansou.example.com", invalid: true)
            case .timeout:
                data.panSou = VodPanSouSettingsFixture(saved: endpoint, failure: FL("连接超时"))
            default:
                data.panSou = VodPanSouSettingsFixture(saved: endpoint, authenticatedService: false, tested: true, authState: .notRequired)
            }
        case .saveError:
            data.saveError = FL("无法保存设置：\(FL("无法写入，请重试。"))")
            data.failedRow = .vod(.streamSearch)
        case .local:
            data.preferences.setLocalFeature(.cinema, to: true)
            data.preferences.cinema.onlineEnrichment = true
            data.preferences.onlinePosterMatching = false
            data.initialAnchor = .libraryTools
        default: break
        }
        return data
    }

    @MainActor func settingsState(_ session: FlayerSession) -> FlayerSettingsState {
        let data = settingsFixture()
        let state = FlayerSettingsState(session: session)
        state.selection = .vod
        state.vodSettingsFixture = data
        state.focus = data.initialAnchor.map(FlayerSettingsFocus.vod)
        let a = VodSource(name: "示例源 A", baseURL: URL(string: "https://a.example.invalid")!, enabled: true) // l10n-ignore
        let b = VodSource(name: "示例源 B", baseURL: URL(string: "https://b.example.invalid")!, enabled: true) // l10n-ignore
        let c = VodSource(name: "示例源 C", baseURL: URL(string: "https://c.example.invalid")!, enabled: false) // l10n-ignore
        state.vodFixture = VodSourceManagerFixture(sources: [a, b, c], states: [
            a.id: .finished(.reachable(latencyMs: 120)), b.id: .testing, c.id: .finished(.timeout),
        ], vodEnabled: data.preferences.vodEnabled)
        return state
    }
}

extension FlayerRenderSurfaces {
    static let vodSettings: [FlayerRenderSurface] = VodSettingsSample.allCases.map { vodSettingsCapture($0) }

    /// The older full-page picture uses the same three sources and default preferences as features-off.
    static func vodSettingsCapture(_ sample: VodSettingsSample, named name: String? = nil) -> FlayerRenderSurface {
        FlayerRenderSurface(name: name ?? sample.rawValue, group: sample.isPanel ? "panel" : "settings", size: sample.size) { env in
            let size = sample.captureSize(textSize: env.options.textSize)
            var built = titledWindow(env, title: sample.isPanel ? FL("广告规则") : FL("Flayer 设置"),
                                     size: size, hidesTitle: sample.isPanel) {
                if sample.isPanel {
                    VodHLSRulesSheet(session: env.session, fixture: sample.panelFixture(height: size.height), close: {})
                        .tint(FlayerPalette.accent)
                } else {
                    FlayerSettingsRoot(state: sample.settingsState(env.session)).flayerTextScaleRoot().flayerHostedRoot()
                }
            }
            built.notes.append(sample.note)
            built.notes.append("Fixture data only. No store, keychain or network access. Native text-field contents and menus may not be visible. Long forms scroll; the image captures the viewport.")
            return built
        }
    }

    static func resetVodSettings(_ session: FlayerSession) {}
}
