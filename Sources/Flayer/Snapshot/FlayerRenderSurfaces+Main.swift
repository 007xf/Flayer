import AppKit
import SwiftUI

extension FlayerRenderSurfaces {
    private static let narrow = CGSize(width: 640, height: 400)
    private static let mini = CGSize(width: 480, height: 270)

    static let main: [FlayerRenderSurface] = [
        .init(name: "player-error", group: "home", usesWindowSize: true) { mainStage($0, .failed) },
        // A drive file that failed to open: with nothing playing the card is the notice at the top of the home page, as for player-error.
        .init(name: "player-error-drive-file", group: "home", usesWindowSize: true) { env in
            var built = mainStage(env, .failed) { session in
                session.model.phase = .failed(FlayerRenderFixture.driveFileMissingFailure)
                session.snapshotFailedOpenDriveName = FlayerRenderFixture.failedDriveName
            }
            built.notes.append("The WebDAV back end's error for HTTP 404 on a file; the detail line names the drive. The back end reports no retry count, so none is shown.")
            return built
        },
        // 重试 pressed: the reopen runs, and in place of the progress card the same error card stays over the video with 正在重试….
        .init(name: "player-error-drive-retrying", group: "player", usesWindowSize: true, overVideo: true) { env in
            // A failed open leaves no media, so the reopen starts from an empty player: no title, position or badges.
            var built = mainStage(env, .opening) { session in
                session.model.media = nil; session.model.position = 0; session.model.duration = nil
                session.model.bufferedRanges = []; session.model.seekableRange = nil
                session.model.chapters = []; session.model.currentChapterIndex = nil; session.model.bookmarks = []
                session.model.tracks = []; session.model.selectedTracks = [:]; session.model.stats = nil
                session.model.capabilities = .init()
                session.ui.retryingError = FlayerRenderFixture.driveFileMissingFailure
                session.snapshotFailedOpenDriveName = FlayerRenderFixture.failedDriveName
            }
            built.notes.append("A retry of the drive file is running on an empty player (no media yet): the card stays, its retry button reads Retrying and is disabled.")
            return built
        },

        // The player
        .init(name: "player-chrome", group: "player", usesWindowSize: true, overVideo: true) { mainStage($0, .playing) },
        .init(name: "player-paused", group: "player", usesWindowSize: true, overVideo: true) { mainStage($0, .paused) },
        .init(name: "player-idle", group: "player", usesWindowSize: true, overVideo: true) { mainStage($0, .playing) { $0.ui.chromeVisible = false } },
        .init(name: "player-narrow", group: "player", size: narrow, overVideo: true) { mainStage($0, .playing) },
        .init(name: "player-fullscreen", group: "player", size: CGSize(width: 1470, height: 924), overVideo: true) { env in
            var built = mainStage(env, .playing, filmShape: 16.0 / 9) { $0.ui.isFullscreen = true }
            built.notes.append("A 16:9 film on a screen that is a little higher: black above and below.")
            return built
        },
        .init(name: "player-long-title", group: "player", usesWindowSize: true, overVideo: true) { env in
            mainStage(env, .playing) { session in
                let title = FlayerRenderSampleText.pick("雾港的回声", latin: "Echoes of Fog Harbor") // l10n-ignore: fixture title
                session.model.media?.title = Array(repeating: title, count: 16).joined(separator: " ")
            }
        },
        .init(name: "player-narrow-list", group: "player", size: narrow, overVideo: true) { mainStage($0, .playing) { $0.ui.inspectorVisible = true; $0.ui.inspectorTab = .video } },
        .init(name: "player-mini", group: "player", size: mini, overVideo: true) { mainStage($0, .playing) { $0.ui.isMiniMode = true } },
        .init(name: "player-scrub-hover-picture", group: "player", usesWindowSize: true, overVideo: true) { scrubHover($0, fraction: 0.35, picture: true) },
        .init(name: "player-scrub-hover-time", group: "player", usesWindowSize: true, overVideo: true) { scrubHover($0, fraction: 0.35, picture: false) },
        .init(name: "player-narrow-scrub-hover-picture", group: "player", size: narrow, overVideo: true) { scrubHover($0, fraction: 0.35, picture: true) },
        .init(name: "player-mini-scrub-hover-picture", group: "player", size: mini, overVideo: true) { scrubHover($0, fraction: 0.35, picture: true, mini: true) },
        .init(name: "player-scrub-hover-edge-start", group: "player", usesWindowSize: true, overVideo: true) { scrubHover($0, fraction: 0, picture: true) },
        .init(name: "player-scrub-hover-edge-end", group: "player", usesWindowSize: true, overVideo: true) { scrubHover($0, fraction: 1, picture: true) },
        .init(name: "player-scrub-preview-network-time-only", group: "player", usesWindowSize: true, overVideo: true) {
            networkScrubHover($0, fraction: 0.80, picture: false)
        },
        .init(name: "player-scrub-preview-network-cached", group: "player", usesWindowSize: true, overVideo: true) {
            networkScrubHover($0, fraction: 0.62, picture: true)
        },
        .init(name: "player-audio-only", group: "player", usesWindowSize: true) { mainStage($0, .audioOnly) },
        .init(name: "player-live", group: "player", usesWindowSize: true, overVideo: true) { mainStage($0, .live) },
        .init(name: "player-live-reconnecting", group: "player", usesWindowSize: true, overVideo: true) { mainStage($0, .liveReconnecting) },
        .init(name: "player-loading", group: "player", usesWindowSize: true, overVideo: true) { env in
            mainStage(env, .playing) { $0.model.phase = .loading }
        },
        .init(name: "player-loading-speed", group: "player", usesWindowSize: true, overVideo: true) { env in
            mainStage(env, .playing) { $0.model.phase = .loading; $0.ui.snapshotBufferWord = PlayerBufferWord.of(bytesPerSecond: 42_000, quiet: nil) }
        },
        .init(name: "player-loading-waited", group: "player", usesWindowSize: true, overVideo: true) { env in
            mainStage(env, .playing) { $0.model.phase = .loading; $0.ui.snapshotBufferWord = PlayerBufferWord.waited(for: 47) }
        },
        .init(name: "player-loading-slow", group: "player", usesWindowSize: true, overVideo: true) { env in
            mainStage(env, .playing) {
                $0.model.phase = .loading; $0.ui.snapshotSlowDrive = true
                $0.ui.snapshotBufferWord = PlayerBufferWord.of(bytesPerSecond: nil, quiet: 72)
            }
        },
        .init(name: "player-buffering", group: "player", usesWindowSize: true, overVideo: true) { mainStage($0, .buffering) },
        .init(name: "player-buffering-speed", group: "player", usesWindowSize: true, overVideo: true) { env in
            mainStage(env, .buffering) { $0.ui.snapshotBufferWord = PlayerBufferWord.of(bytesPerSecond: 2_400_000, quiet: nil) }
        },
        .init(name: "player-buffering-quiet", group: "player", usesWindowSize: true, overVideo: true) { env in
            mainStage(env, .buffering) { $0.ui.snapshotBufferWord = PlayerBufferWord.of(bytesPerSecond: 2_400_000, quiet: 12) }
        },
        .init(name: "player-buffering-waited", group: "player", usesWindowSize: true, overVideo: true) { env in
            mainStage(env, .buffering) { $0.ui.snapshotBufferWord = PlayerBufferWord.waited(for: 150) }
        },
        .init(name: "player-buffering-waited-list", group: "player", usesWindowSize: true, overVideo: true) { env in
            mainStage(env, .buffering) {
                $0.ui.inspectorTab = .info; $0.ui.inspectorVisible = true
                $0.ui.snapshotBufferWord = PlayerBufferWord.waited(for: 47)
            }
        },
        .init(name: "player-buffering-slow", group: "player", usesWindowSize: true, overVideo: true) { env in
            mainStage(env, .buffering) { $0.ui.snapshotSlowDrive = true; $0.ui.snapshotBufferWord = PlayerBufferWord.of(bytesPerSecond: 42_000, quiet: nil) }
        },
        // The connection broke in the middle of a film, and the film stopped.
        .init(name: "player-error-midway", group: "player", usesWindowSize: true, overVideo: true) { env in
            mainStage(env, .playing) { $0.model.phase = .failed(FlayerRenderFixture.brokenOffFailure) }
        },
        .init(name: "player-ended", group: "player", usesWindowSize: true, overVideo: true) { mainStage($0, .ended) },
        .init(name: "player-ended-single", group: "player", usesWindowSize: true, overVideo: true) { env in
            mainStage(env, .ended) { _ in env.fixture.useSingleItemPlaylist() }
        },
        .init(name: "player-ended-countdown", group: "player", usesWindowSize: true, overVideo: true) { env in
            // The countdown is parked an hour ahead and its clock frozen five seconds before the deadline, so it reads 5 in every run.
            let deadline = Date(timeIntervalSinceReferenceDate: floor(Date.timeIntervalSinceReferenceDate) + 3600)
            var built = mainStage(env, .ended, countdownNow: deadline.addingTimeInterval(-5)) {
                $0.controller.autoAdvance.begin(title: "Deep Sea S01E03", deadline: deadline)
            }
            built.notes.append("The auto-advance countdown is frozen at 5 seconds; in the app it counts down.")
            return built
        },
        .init(name: "player-subtitle", group: "player", usesWindowSize: true, overVideo: true) { env in
            mainStage(env, .playing) {
                $0.model.capabilities.rendersSubtitlesInEngine = false
                $0.model.subtitleCue = FlayerSubtitleCue(primary: AttributedString("Wait for the light to reach the ridge."),
                                                         secondary: AttributedString(FlayerRenderFixture.secondarySubtitleText))
            }
        },
        .init(name: "player-translation", group: "player", usesWindowSize: true, overVideo: true) { env in
            mainStage(env, .playing) {
                $0.model.translationJobs = [FlayerTranslationJob(sourceName: "Alpine Trail.en.srt", engine: .apple, targetLanguage: "zh-Hans",
                                                                 mode: .bilingual, completedSegments: 12, totalSegments: 40, state: .running)]
            }
        },
        .init(name: "player-volume-bar", group: "player", usesWindowSize: true, overVideo: true) { env in
            var built = mainStage(env, .playing, expandedControls: true)
            built.notes.append("The bar beside the speaker as it is under the pointer.")
            return built
        },
        .init(name: "player-volume-expanded", group: "player", usesWindowSize: true, overVideo: true) { env in
            var built = mainStage(env, .playing) { $0.ui.inspectorVisible = true; $0.ui.inspectorTab = .audio }
            built.notes.append("The volume stands at the head of the sound list.")
            return built
        },

        .init(name: "player-volume-low", group: "player", usesWindowSize: true, overVideo: true) { env in
            var built = mainStage(env, .playing) { $0.ui.inspectorVisible = true; $0.ui.inspectorTab = .audio; $0.model.volume = 0.25; $0.model.isMuted = false }
            built.notes.append("Volume 25 %: one wave is lit, the other two are faint (the variable value of speaker.wave.3.fill).")
            return built
        },
        .init(name: "player-volume-muted", group: "player", usesWindowSize: true, overVideo: true) { env in
            var built = mainStage(env, .playing) { $0.ui.inspectorVisible = true; $0.ui.inspectorTab = .audio; $0.model.isMuted = true }
            built.notes.append("Muted: the slashed speaker, no variable value.")
            return built
        },

        // OSD and HUD toasts
        .init(name: "osd-message", group: "osd", usesWindowSize: true, overVideo: true) { env in
            mainStage(env, .playing) { $0.ui.osd = FlayerOSDItem(symbol: "goforward", text: FL("快进 10 秒")) }
        },
        .init(name: "osd-volume", group: "osd", usesWindowSize: true, overVideo: true) { env in
            mainStage(env, .playing) { $0.ui.osd = FlayerOSDItem(symbol: FlayerVolumeGlyph.waves, text: FlayerRenderFixture.volumeOSDText(0.8), level: 0.8, symbolValue: 0.8) }
        },
        .init(name: "osd-volume-muted", group: "osd", usesWindowSize: true, overVideo: true) { env in
            mainStage(env, .playing) {
                $0.model.isMuted = true
                $0.ui.osd = FlayerOSDItem(symbol: FlayerVolumeGlyph.symbol(volume: 0.8, isMuted: true), text: FL("静音"), level: 0)
            }
        },
        .init(name: "osd-hold-forward", group: "osd", usesWindowSize: true, overVideo: true) { env in
            mainStage(env, .playing) { $0.ui.holdIndicator = FlayerHoldIndicator(direction: .forward, rate: 2) }
        },
        .init(name: "osd-hold-backward", group: "osd", usesWindowSize: true, overVideo: true) { env in
            mainStage(env, .playing) { $0.ui.holdIndicator = FlayerHoldIndicator(direction: .backward, rate: 2) }
        },
        .init(name: "hud-brief-info", group: "osd", usesWindowSize: true, overVideo: true) { env in
            mainStage(env, .playing) { $0.ui.chromeVisible = false }
        },

        // Overlays
        .init(name: "overlay-palette", group: "overlay", usesWindowSize: true, overVideo: true) { mainStage($0, .playing, recents: true) { $0.ui.overlay = .palette } },
        .init(name: "overlay-palette-home", group: "overlay", usesWindowSize: true) { homeStage($0, .many) { $0.ui.overlay = .palette } },
        .init(name: "overlay-quick-search-files-home", group: "overlay", usesWindowSize: true) { env in
            let built = homeStage(env, .many) { $0.ui.overlay = .quickSearch(.files) }
            try env.fixture.useOverlayPaths(home: true)
            return built
        },
        .init(name: "overlay-quick-search-live-home", group: "overlay", usesWindowSize: true) { env in
            homeStage(env, .many) { $0.ui.overlay = .quickSearch(.live) }
        },
        .init(name: "overlay-favorites-home", group: "overlay", usesWindowSize: true) { env in
            homeStage(env, .many) { $0.ui.overlay = .favorites }
        },
        .init(name: "overlay-drive-browser-home", group: "overlay", usesWindowSize: true) { env in
            var built = homeStage(env, .many) { $0.ui.overlay = .nasBrowser }
            built.notes.append("The real overlay with its own state: no fixture drives, so it shows the empty browser.")
            return built
        },
        .init(name: "overlay-open-url", group: "overlay", usesWindowSize: true) { env in
            homeStage(env, .many) { $0.ui.overlay = .openURL }
        },
        .init(name: "overlay-open-live", group: "overlay", usesWindowSize: true) { env in
            homeStage(env, .many) { $0.ui.pendingURLText = "https://live.bilibili.com/21452505"; $0.ui.overlay = .live }
        },
        .init(name: "overlay-translate", group: "overlay", usesWindowSize: true, overVideo: true) { mainStage($0, .playing) { $0.ui.overlay = .translate } },
        .init(name: "overlay-translate-jobs", group: "overlay", usesWindowSize: true, overVideo: true) { env in
            mainStage(env, .playing) {
                $0.model.translationJobs = [FlayerTranslationJob(sourceName: "Alpine Trail.en.srt", engine: .apple, targetLanguage: "zh-Hans",
                                                                 mode: .bilingual, completedSegments: 12, totalSegments: 40, skippedCues: 3, state: .running)]
                $0.ui.overlay = .translate
            }
        },
        .init(name: "overlay-translate-failed", group: "overlay", usesWindowSize: true, overVideo: true) { env in
            mainStage(env, .playing) {
                $0.model.translationJobs = [FlayerTranslationJob(sourceName: "Alpine Trail.en.srt", engine: .deepLX, targetLanguage: "zh-Hans",
                                                                 mode: .translatedOnly, completedSegments: 12, totalSegments: 40,
                                                                 state: .failed(FlayerRenderFixture.translationConnectionFailure))]
                $0.ui.overlay = .translate
            }
        },
        .init(name: "overlay-quick-search-files", group: "overlay", usesWindowSize: true, overVideo: true) { env in
            let built = mainStage(env, .playing, recents: true) { $0.ui.overlay = .quickSearch(.files) }
            try env.fixture.useOverlayPaths()
            return built
        },
        .init(name: "overlay-quick-search-menus", group: "overlay", usesWindowSize: true, overVideo: true) { env in
            mainStage(env, .playing, recents: true) { $0.ui.overlay = .quickSearch(.menus) }
        },
        .init(name: "overlay-quick-search-live", group: "overlay", usesWindowSize: true, overVideo: true) { env in
            mainStage(env, .playing, recents: true) { $0.ui.overlay = .quickSearch(.live) }
        },
        .init(name: "overlay-quick-search-playing", group: "overlay", usesWindowSize: true, overVideo: true) { env in
            mainStage(env, .playing, recents: true) { session in
                env.fixture.useOverlayPlaylist()
                session.ui.overlay = .quickSearch(.playing)
            }
        },
        .init(name: "overlay-quick-search-remote", group: "overlay", usesWindowSize: true, overVideo: true) { env in
            mainStage(env, .playing, recents: true) { $0.ui.overlay = .quickSearch(.remote) }
        },
        .init(name: "overlay-subtitle-browser", group: "overlay", usesWindowSize: true, overVideo: true) { mainStage($0, .playing) { $0.ui.overlay = .subtitleBrowser } },
        .init(name: "overlay-scene-browser-time", group: "overlay", usesWindowSize: true, overVideo: true) { mainStage($0, .playing) { $0.ui.overlay = .sceneBrowser(.time) } },
        .init(name: "overlay-scene-browser-chapters", group: "overlay", usesWindowSize: true, overVideo: true) { mainStage($0, .playing) { $0.ui.overlay = .sceneBrowser(.chapters) } },
        .init(name: "overlay-favorites", group: "overlay", usesWindowSize: true, overVideo: true) { env in
            mainStage(env, .playing, recents: true) { $0.ui.overlay = .favorites }
        },
        .init(name: "overlay-properties", group: "overlay", usesWindowSize: true, overVideo: true) { env in
            let file = env.fixture.playingFile
            return mainStage(env, .playing) { $0.ui.overlay = .properties(file) }
        },
    ]
}
