import AppKit

/// The 直播 page of the main window. The rooms are invented; no address is asked for anything.
extension FlayerRenderSurfaces {
    private static let narrow = CGSize(width: 700, height: 720)
    private typealias Room = FlayerRenderHomeFixture.LiveRoomSpec
    private static let wide = CGSize(width: 640, height: 360), upright = CGSize(width: 360, height: 640)
    private static var rooms: [Room] { [
        Room(url: "https://live.bilibili.com/21452505", title: FlayerRenderSampleText.pick("通宵打通旧作，今晚一定通关", latin: "Finishing the old one tonight"),  // l10n-ignore
             streamer: FlayerRenderSampleText.pick("老街机厅", latin: "Arcade Corner"), cover: (.city, wide), hoursAgo: 0),  // l10n-ignore
        Room(url: "https://www.huya.com/660000", title: FlayerRenderSampleText.pick("星环战记重播：第二季全集连播，周末不停", latin: "Ring Saga reruns: all of season two, all weekend"),  // l10n-ignore
             streamer: FlayerRenderSampleText.pick("星环放映室", latin: "Ring Room"), cover: (.astronaut, wide), hoursAgo: 1),  // l10n-ignore
        // Held upright, as on a phone.
        Room(url: "https://live.douyin.com/80017709309", title: FlayerRenderSampleText.pick("早晨的渔港", latin: "Morning Harbor"),  // l10n-ignore
             streamer: FlayerRenderSampleText.pick("阿港出海", latin: "Harbor Boats"), cover: (.train, upright), hoursAgo: 26),  // l10n-ignore
        Room(url: "https://www.twitch.tv/fixtureroom", title: "Harbor Cam, day and night", streamer: "Harbor Cam", cover: (.lighthouse, CGSize(width: 640, height: 480)), hoursAgo: 50),
        // Nobody named the streamer; no picture was kept.
        Room(url: "https://www.douyu.com/60937", title: FlayerRenderSampleText.pick("深夜电台", latin: "Night Radio"), hoursAgo: 24 * 5),  // l10n-ignore
        Room(url: "https://www.huya.com/881200", hoursAgo: 24 * 12),
    ] }
    /// Records from before anything was kept but the address.
    private static var oldRooms: [Room] { [
        Room(url: "https://live.bilibili.com/21452505", hoursAgo: 0), Room(url: "https://www.huya.com/660000", hoursAgo: 1), Room(url: "https://www.douyu.com/60937", hoursAgo: 26),
        Room(url: "https://www.twitch.tv/fixtureroom", hoursAgo: 50), Room(url: "https://live.douyin.com/80017709309", hoursAgo: 24 * 5),
        Room(url: "https://www.youtube.com/watch?v=fixtureroom", hoursAgo: 24 * 12), Room(url: "https://kick.com/fixtureroom", hoursAgo: 24 * 40),
    ] }
    private static let long = "https://live.bilibili.com/21452505?live_from=85001&spm_id_from=333.1007.top_right_bar_window_history.content.click&visit_id=fixture"

    private static let magnet = "magnet:?xt=urn:btih:0102030405060708090a0b0c0d0e0f1011121314&dn=fixture&tr=http://tracker.example.invalid/announce"

    private static func livePage(_ env: FlayerRenderEnv, rooms: [FlayerRenderHomeFixture.LiveRoomSpec]? = nil, section: LiveSection = .recent, address: String = "",
                                 failed: Bool = false) -> FlayerRenderBuilt {
        homeStage(env, .many) { session in
            session.ui.navigation.select(.live)
            session.ui.liveAddress = address
            session.ui.liveSection = section
            session.ui.liveFieldWantsFocus = false
            try? env.fixture.homeFixture().watchLiveRooms(rooms ?? Self.rooms)
            if failed { session.model.phase = .failed(FlayerRenderFixture.serverUnreachableFailure) }
        }
    }

    static let live: [FlayerRenderSurface] = [
        .init(name: "live-page", group: "live", usesWindowSize: true) { livePage($0) },
        .init(name: "live-page-700", group: "live", size: narrow) { livePage($0) },
        .init(name: "live-page-old-records", group: "live", usesWindowSize: true) { livePage($0, rooms: oldRooms) },
        .init(name: "live-page-platforms", group: "live", usesWindowSize: true) { livePage($0, section: .platforms) },
        .init(name: "live-page-platforms-700", group: "live", size: narrow) { livePage($0, section: .platforms) },
        .init(name: "live-page-recognised", group: "live", usesWindowSize: true) { livePage($0, address: "https://live.bilibili.com/21452505") },
        .init(name: "live-page-long-address", group: "live", usesWindowSize: true) { livePage($0, address: long) },
        .init(name: "live-page-recognised-700", group: "live", size: narrow) { livePage($0, address: long) },
        .init(name: "live-page-unrecognised", group: "live", usesWindowSize: true) { livePage($0, address: "https://example.com/watch/88") },
        .init(name: "live-page-unrecognised-700", group: "live", size: narrow) { livePage($0, address: "https://example.com/watch/88") },
        .init(name: "live-page-refused", group: "live", usesWindowSize: true) { livePage($0, address: "http://192.168.1.20/room") },
        .init(name: "live-page-refused-700", group: "live", size: narrow) { livePage($0, address: "http://192.168.1.20/room") },
        .init(name: "live-page-handoff", group: "live", usesWindowSize: true) { livePage($0, address: magnet) },
        .init(name: "live-page-handoff-700", group: "live", size: narrow) { livePage($0, address: magnet) },
        .init(name: "live-page-no-history", group: "live", usesWindowSize: true) { livePage($0, rooms: []) },
        .init(name: "live-page-failed", group: "live", usesWindowSize: true) { livePage($0, failed: true) },
    ]
}
