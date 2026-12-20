import AppKit

extension FlayerRenderSurfaces {
    /// The window of the narrow notice surface: a two-row transport bar.
    private static let vodPlayerNarrow = CGSize(width: 528, height: 360)

    /// The 影视 episode the player surfaces play: 时轨之门, episode 5. The window is marked a fixture, so nothing reads or builds the backend.
    private static func vodEpisodeFixture(_ session: FlayerSession, markers: VodSkipPoints? = nil, duration: Double? = nil,
                                          upgrade: Bool = false, openPanel: Bool? = nil) {
        let identity = VodStableIdentity(titleKey: "3f9a1c7e5b2d4086", episodeNumber: 5, displayName: "episode-5")
        if let existing = session.model.media {
            session.model.media = FlayerMediaInfo(
                title: "时轨之门 第 5 集", subtitle: nil, sourceURL: VodURLCodec.encode(identity),  // l10n-ignore
                isLive: false, isAudioOnly: false, container: existing.container,
                videoCodec: existing.videoCodec, videoProfile: existing.videoProfile, bitDepth: existing.bitDepth,
                width: existing.width, height: existing.height, framesPerSecond: existing.framesPerSecond,
                audioCodec: existing.audioCodec, audioChannels: existing.audioChannels, audioSampleRate: existing.audioSampleRate,
                bitrate: existing.bitrate, hardwareDecoding: existing.hardwareDecoding, engine: existing.engine, renderer: existing.renderer)
        }
        if let duration {
            session.model.duration = duration
            session.model.seekableRange = 0...duration
            session.model.bufferedRanges = [0...(session.model.position + 330)]
        }
        // An episode stream has no chapters of its own: the band and the hover label are what the picture is about.
        session.model.chapters = []; session.model.currentChapterIndex = nil
        session.vodPendingUndo.isFixture = true
        // Use the real switch setter: source explanations live in the supply options, not the generic feature set.
        FlayerPreferencesStore.shared.value.vodEnabled = true
        for feature in vodPlayerPictureSwitches { FlayerPreferencesStore.shared.value.setVodOptIn(feature, to: true) }
        // The transport bar's line menu draws the fixture's model, so it never reads the store.
        var panel = linePanelFixture(upgraded: upgrade)
        let data = panel.data
        let menu = VodLineMenuRules.model(title: data.title, probes: data.probes, current: data.chosen, manual: nil, isSwitching: false)
        session.snapshotVodLineMenu = menu
        session.ui.vodPlayback = FlayerVodPlaybackUIState(titleKey: identity.titleKey, episodeNumber: 5, markers: markers)
        if upgrade { session.ui.showActionNotice(upgradeItem(menuLabel: menu.label)) }
        if let showingReasons = openPanel {
            panel.reasonsExpanded = showingReasons
            session.snapshotVodDetail = panel
            session.ui.vodPlayback.adStatus = .skipped(3)
            session.ui.vodPlayback.linePanelShowsReasons = showingReasons
            session.ui.overlay = .vodDetail
        }
    }

    /// The switches the player pictures turn on (and `resetVodPlayer` turns off again).
    private static let vodPlayerPictureSwitches: [VodFeature] = [.skipPoints, .midrollSkips, .autoNextEpisode, .hlsEdits, .sourceExplanations]

    private static func skipNotice(_ text: String) -> FlayerActionNoticeItem {
        FlayerActionNoticeItem(symbol: "forward.end", text: text, actionTitle: FL("撤销"), action: .undoSkip(UUID()),
                               deadline: Date().addingTimeInterval(3600), pausesOnHover: false)
    }

    /// Use the actual menu label, including the localized fallback name of an unnamed line.
    private static func upgradeItem(menuLabel: String) -> FlayerActionNoticeItem {
        FlayerActionNoticeItem(symbol: "sparkles", text: VodUpgradeNoticeRules.text(menuLabel: menuLabel), actionTitle: FL("线路…"),
                               action: .openLinePanel, deadline: Date().addingTimeInterval(3600), pausesOnHover: true)
    }

    /// The skip points of the band surfaces: the opening, one mid-roll segment and the ending of a 46-minute episode.
    private static let bandMarkers = VodSkipPoints(introEnd: 95, outroStart: 2610, middle: [VodMarkerInterval(start: 1200, end: 1290)])
    private static let bandDuration = 46.0 * 60

    /// The line panel over the video: 时轨之门 episode 5 with two sources, whose lines are measured. The panel reads the fixture of the
    /// detail layer in place of the store.
    private static func linePanelFixture(upgraded: Bool) -> VodDetailFixture {
        func line(_ index: Int) -> VodPlayLine {
            VodPlayLine(index: index, name: "", episodes: (1...24).map { number in
                VodEpisode(number: number, label: "\(number)", streamURL: URL(string: "https://v.example.invalid/\(index)/\(number).m3u8")!)
            })
        }
        func source(_ name: String, _ host: String) -> VodSource { VodSource(name: name, baseURL: URL(string: "https://\(host).example.invalid")!, enabled: true) }
        let a = source("示例源 A", "a"), b = source("示例源 B", "b")  // l10n-ignore
        let a1 = line(0), a2 = line(1), b1 = line(0)
        func offer(_ source: VodSource, _ lines: [VodPlayLine]) -> VodOffer {
            VodOffer(source: source, vodID: "时轨之门-\(source.name)", title: "时轨之门", year: 2024, lines: lines, detailLoaded: true)  // l10n-ignore
        }
        let offerA = offer(a, [a1, a2]), offerB = offer(b, [b1])
        let title = VodTitle(id: "m:时轨之门", titleKey: "3f9a1c7e5b2d4086", title: "时轨之门", year: 2024, remarks: "全 24 集", offers: [offerA, offerB])  // l10n-ignore
        var data = VodDetailData(title: title)
        let chosen = upgraded ? a2 : a1
        let alternate = upgraded ? a1 : a2
        data.chosen = VodDetailRules.selection(offerA, chosen)
        let now = Date()
        func health(successes: Int) -> VodSourceHealth {
            var value = VodSourceHealth()
            for _ in 0..<successes { value.record(nil, at: now) }
            value.record(.timeout, at: now)
            return value
        }
        data.sourceHealth = [a.id: health(successes: 24), b.id: health(successes: 3)]
        data.reasonSourceNames = [a.id: a.name, b.id: b.name]
        data.thresholds = .init(minimumHeight: 1080, minimumBitrate: 0)
        var decisions: [VodLineDecision] = []
        for (offer, line, height, speed) in [(offerA, chosen, 1080, 5_800_000.0), (offerA, alternate, 720, 2_100_000.0), (offerB, b1, 720, 3_000_000.0)] {
            let selection = VodDetailRules.selection(offer, line)
            let bitrate = Int(speed * 8 / 3)
            data.probes[selection] = VodLineProbeResult(selection: selection, playable: true, episodeCount: 24, resolutionHeight: height,
                                                        bandwidthBitsPerSecond: bitrate, measuredBytesPerSecond: speed)
            let eligible = height >= data.thresholds.minimumHeight
            let success = data.sourceHealth[selection.sourceID]?.successRate ?? 0
            decisions.append(.init(sourceID: selection.sourceID, line: selection, eligible: eligible, reason: eligible ? .chosen : .lowResolution,
                                   rank: eligible ? 1 : nil, rankScorePercent: eligible ? 100 : 0, healthPercent: Int((success * 100).rounded()),
                                   resolutionHeight: height, bitrate: bitrate, episodeCount: 24, fluencyBand: VodFluencyRating.smooth.rawValue))
        }
        data.reasons = decisions
        var summary = VodTitleWatchSummary.empty
        summary.watchedEpisodes = Set(1...4)
        summary.progressByEpisode = [5: 0.4]
        summary.resumeEpisode = 5
        summary.resumePosition = 560
        data.watch = summary
        return VodDetailFixture(data: data, poster: nil)
    }

    /// The panel's stage: the playing 影视 episode, the ad status of the playback and the panel over the video.
    private static func linePanelStage(_ env: FlayerRenderEnv, showingReasons: Bool) -> FlayerRenderBuilt {
        var built = mainStage(env, .playing) { session in
            vodEpisodeFixture(session, openPanel: showingReasons)
        }
        built.notes.append("The panel draws the fixture of the detail layer; the reasons part is the vod-detail group's component, which this group only places (collapsed, or open when the menu asked for the reasons).")
        return built
    }

    static let vodPlayer: [FlayerRenderSurface] = [
        .init(name: "player-vod-line-panel", group: "player", usesWindowSize: true, overVideo: true) { env in linePanelStage(env, showingReasons: false) },
        .init(name: "player-vod-line-panel-reasons", group: "player", size: CGSize(width: 1180, height: 900), overVideo: true) { env in
            linePanelStage(env, showingReasons: true)
        },
        .init(name: "player-vod-action-notice-skip", group: "player", usesWindowSize: true, overVideo: true) { env in
            var built = mainStage(env, .playing) { session in
                vodEpisodeFixture(session)
                session.ui.showActionNotice(skipNotice(FL("已跳过片头")))
            }
            built.notes.append("The notice has no OSD above it and sits where the OSD would; the controls are shown.")
            return built
        },
        .init(name: "player-vod-action-notice-under-osd", group: "player", usesWindowSize: true, overVideo: true) { env in
            var built = mainStage(env, .playing) { session in
                vodEpisodeFixture(session)
                session.ui.osd = FlayerOSDItem(symbol: "scissors", text: FL("已跳过 \(3) 个广告片段"))
                session.ui.showActionNotice(skipNotice(FL("已跳过片头")))
            }
            built.notes.append("The OSD keeps its place; the notice stands under it.")
            return built
        },
        .init(name: "player-vod-action-notice-upgrade", group: "player", usesWindowSize: true, overVideo: true) { env in
            var built = mainStage(env, .playing) { session in
                vodEpisodeFixture(session, upgrade: true)
                session.ui.chromeVisible = false
            }
            built.notes.append("The controls are hidden; the notice stays (it is not part of them).")
            return built
        },
        .init(name: "player-vod-action-notice-narrow", group: "player", size: vodPlayerNarrow, overVideo: true) { env in
            mainStage(env, .playing) { session in
                vodEpisodeFixture(session, upgrade: true)
            }
        },
        .init(name: "player-vod-action-notice-inspector", group: "player", usesWindowSize: true, overVideo: true) { env in
            var built = mainStage(env, .playing) { session in
                vodEpisodeFixture(session, upgrade: true)
                session.ui.inspectorVisible = true
                if let media = session.model.media, let url = media.sourceURL {
                    // Mark the playlist for restoration by the fixture's next reset; keep the five remaining sample rows.
                    env.fixture.useSingleItemPlaylist()
                    let playing = MediaSource(url: url, kind: .url, title: media.title)
                    let rest = env.fixture.recentFiles.dropFirst().map { MediaSource(url: $0, kind: .file) }
                    env.fixture.playlist.load(sources: [playing] + rest)
                }
            }
            built.notes.append("The inspector is open: the notice's greatest width leaves its column free.")
            return built
        },
        .init(name: "player-vod-skip-band", group: "player", usesWindowSize: true, overVideo: true) { env in
            var built = mainStage(env, .playing) { vodEpisodeFixture($0, markers: bandMarkers, duration: bandDuration) }
            built.notes.append("The opening, one mid-roll segment and the ending are drawn as thin bands under the timeline.")
            return built
        },
        .init(name: "player-vod-skip-band-hover", group: "player", usesWindowSize: true, overVideo: true) { env in
            // 45:30 of a 46:00 episode: inside the ending, which starts at 43:30.
            var built = mainStage(env, .playing, scrubPreview: FlayerScrubberPreviewOverride(fraction: (45 * 60 + 30) / bandDuration, image: nil)) {
                vodEpisodeFixture($0, markers: bandMarkers, duration: bandDuration)
            }
            built.notes.append("The pointer is parked at 45:30, inside the ending: the card's time line carries 片尾（自动跳过）.")  // l10n-ignore
            return built
        },
        .init(name: "player-vod-ended-countdown", group: "player", usesWindowSize: true, overVideo: true) { env in
            let deadline = Date(timeIntervalSinceReferenceDate: floor(Date.timeIntervalSinceReferenceDate) + 3600)
            var built = mainStage(env, .ended, countdownNow: deadline.addingTimeInterval(-5)) { session in
                vodEpisodeFixture(session)
                session.ui.vodPlayback.nextEpisodeNumber = 6
                session.controller.autoAdvance.begin(title: "时轨之门 第 6 集", deadline: deadline)  // l10n-ignore
            }
            built.notes.append("The countdown is frozen at 5 seconds; the title names the next episode by its number.")
            return built
        },
        .init(name: "player-live-behind", group: "player", usesWindowSize: true, overVideo: true) { env in
            var built = mainStage(env, .live) { $0.vodPendingUndo.liveState = (behind: true, returning: false) }
            built.notes.append("The coordinator's behind-the-live-edge value cannot be set in a fixture: the session's fixture slot stands in for it.")
            return built
        },
        .init(name: "player-live-returning", group: "player", usesWindowSize: true, overVideo: true) { env in
            var built = mainStage(env, .live) { $0.vodPendingUndo.liveState = (behind: false, returning: true) }
            built.notes.append("On the way back to the live edge: the badge says so and is disabled. The value is the fixture slot's.")
            return built
        },
    ]

    static func resetVodPlayer(_ session: FlayerSession) {
        session.vodPendingUndo.isFixture = false
        session.vodPendingUndo.liveState = nil
        session.snapshotVodLineMenu = nil
        for feature in vodPlayerPictureSwitches { FlayerPreferencesStore.shared.value.setVodOptIn(feature, to: false) }
    }
}
