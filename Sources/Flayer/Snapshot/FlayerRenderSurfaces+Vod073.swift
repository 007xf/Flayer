import AppKit
import SwiftUI

/// Synthetic, local-only regression surfaces, independent of the older detail and playback-health reference lists.
extension FlayerRenderSurfaces {
    static func vod073DetailFixture() -> VodDetailFixture {
        guard case .detail(var fixture) = VodDetailSample.allOff.presentation() else {
            preconditionFailure("The all-off sample must present a title.")
        }
        // One pale poster (including a white highlight) exercises the real backdrop preparation.
        fixture.poster = NSImage(size: NSSize(width: 264, height: 396), flipped: false) { rect in
            NSColor(srgbRed: 1, green: 0.98, blue: 0.86, alpha: 1).setFill()
            rect.fill()
            NSColor.white.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: rect.width / 4, dy: rect.height / 4)).fill()
            return true
        }
        fixture.data.isProbing = false
        fixture.data.manual = fixture.data.probes.first(where: { !$0.value.playable })?.key
        fixture.data.watch.progressByEpisode[6] = 0.65
        if let source = fixture.data.title.offers.first?.source.id {
            var record = VodSourceHealth()
            let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
            for _ in 0..<3 { record.record(nil, at: now) }
            record.record(.timeout, at: now)
            record.recordPlayback(.openFailure)
            fixture.data.sourceHealth[source] = record
        }
        return fixture
    }

    static func vod073SourceFixture() -> VodSourceManagerFixture {
        var fixture = vodHealthFixture()
        // Return targets Add here; the existing empty/invalid panel pictures cover the Done state.
        fixture.draft = VodSourceDraft(address: "https://catalog.example.invalid/api", name: "", addressVisited: true)
        let second = fixture.sources[1].id
        fixture.states[second] = .finished(.timeout)
        fixture.healthModels[second] = .init(state: .record(percent: 75, consecutiveFailures: 0, lastFailure: nil, lastFailureAt: nil),
                                            playback: .openFailure)
        return fixture
    }

    static func vod073LongFilterFixture() -> VodPageFixture {
        guard var fixture = vodPageFixture(named: "vod-browse-narrow-640"), var browse = fixture.browse,
              let source = browse.sources.firstIndex(where: { $0.id == browse.selection.sourceID }) else {
            preconditionFailure("The category sample must have a selected source.")
        }
        let name = String(repeating: FL("管理影视源") + " · ", count: 24)
        browse.sources[source].name = name + "A"
        browse.categories = .loaded([VodSourceCategory(id: 101, parentID: nil, name: name + "B"),
                                    VodSourceCategory(id: 102, parentID: 101, name: name + "C")])
        browse.selection.categoryID = 102
        fixture.browse = browse
        return fixture
    }

    static func vod073BusyFeedFixture() -> VodSourceManagerFixture {
        var fixture = vodManagerFixture()
        fixture.features = VodSourceManagerFeatures(vodEnabled: true, importing: true, feeds: true)
        fixture.subpage = .addFeed
        fixture.feedDraft = VodFeedDraft(address: "https://lists.example.invalid/tvbox.json", days: 7, isBusy: true)
        return fixture
    }

    static let vod073: [FlayerRenderSurface] = [
        .init(name: "vod-073-browse-long-filters", group: "vod", size: CGSize(width: 640, height: 700)) { env in
            let fixture = vod073LongFilterFixture()
            return homeStage(env, .many) { session in
                FlayerPreferencesStore.shared.value.vodEnabled = true
                session.snapshotVodPage = fixture
                session.ui.navigation.select(.vod)
            }
        },
        .init(name: "vod-073-busy-feed", group: "panel", size: CGSize(width: 520, height: 380)) { env in
            let size = CGSize(width: 520, height: 380)
            return titledWindow(env, title: FL("影视源"), size: size, hidesTitle: true) {
                VodSourceManagerSheet(session: env.session, focusAddress: false, fixture: vod073BusyFeedFixture(), heightOverride: size.height, close: {})
                    .tint(FlayerPalette.accent).flayerTextScaleRoot()
            }
        },
        .init(name: "vod-073-detail-light-poster-progress-health", group: "vod", size: CGSize(width: 1180, height: 1380)) { env in
            var result = homeStage(env, .many) { session in
                FlayerPreferencesStore.shared.value.vodEnabled = true
                session.snapshotVodDetail = vod073DetailFixture()
                session.ui.navigation.select(.vod)
            }
            result.notes.append("Pale synthetic poster with a white highlight; episode 5 selected at 40%, episode 6 unselected at 65%; source A has a 75% catalogue record and a playback-open fault; an unavailable manual line is selected.")
            return result
        },
        .init(name: "vod-073-sources-two-badges", group: "panel", size: CGSize(width: 520, height: 775)) { env in
            let size = CGSize(width: 520, height: 775)
            var result = titledWindow(env, title: FL("影视源"), size: size, hidesTitle: true) {
                VodSourceManagerSheet(session: env.session, focusAddress: false, fixture: vod073SourceFixture(), heightOverride: size.height, close: {})
                    .tint(FlayerPalette.accent).flayerTextScaleRoot()
            }
            result.notes.append("Shipping-width source panel with a valid synthetic draft. Row B has a test result plus both a 75% catalogue record and a playback-open fault on its address line.")
            return result
        }
    ]
}
