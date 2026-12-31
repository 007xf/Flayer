import AppKit
import SwiftUI

extension FlayerRenderSurfaces {
    /// The file organizer form on one of its pages, the way `FlayerDialog` presents it. `largestText` photographs it at the largest
    /// interface text size, whatever the run asks for.
    private static func organizerDialog(_ name: String, note: String, largestText: Bool = false,
                                        model: @escaping @MainActor () -> FileOrganizerModel) -> FlayerRenderSurface {
        .init(name: name, group: "dialog") { env in
            env.fixture.apply(.playing)
            if largestText { FlayerPreferencesStore.shared.value.interfaceTextSize = .largest }
            let shown = model()
            let hosting = FlayerDialog.hostingView(width: FlayerMetrics.dialogWideWidth, content: env.decorate(FileOrganizerView(model: shown)))
            let size = hosting.fittingSize
            var built = FlayerRenderBuilt(view: hosting)
            built.size = CGSize(width: ceil(size.width), height: ceil(size.height))
            built.titled = true
            built.configureWindow = { window in
                FlayerDialog.configure(window)
                for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] { window.standardWindowButton(button)?.isHidden = true }
            }
            built.notes.append("Shown as a stand-alone panel; in the app it is a sheet on the player window. The fixture reads no disk and builds no cinema or library object.")
            built.notes.append(note)
            return built
        }
    }


    // MARK: Offline prefetch popover, management form, the WebDAV grant, the cinema removal

    /// The popover's content in a card, as a popover shows it. A popover is a window of its own that the offscreen renderer cannot capture,
    /// so its content view is drawn on its own, with its own fill and edge; the arrow is not drawn.
    private static func offlinePopover(_ name: String, note: String, largestText: Bool = false,
                                       data: @escaping @MainActor () -> OfflinePrefetchPopoverData) -> FlayerRenderSurface {
        .init(name: name, group: "popover", size: CGSize(width: FlayerMetrics.offlinePopoverWidth, height: 360)) { env in
            env.fixture.apply(.playing)
            if largestText { FlayerPreferencesStore.shared.value.interfaceTextSize = .largest }
            let card = OfflinePrefetchPopoverBody(data: data())
                .background(FlayerPalette.Surface.background)
                .flayerTextScaleRoot()
            let hosting = NSHostingView(rootView: env.decorate(card.flayerHostedRoot()))
            let size = hosting.fittingSize
            var built = FlayerRenderBuilt(view: hosting)
            built.size = CGSize(width: ceil(size.width), height: ceil(size.height))
            built.titled = false
            built.notes.append("The content of the popover drawn on its own (a real popover is a separate window the renderer cannot capture); no arrow. The fixture builds no offline service and reads no disk.")
            built.notes.append(note)
            return built
        }
    }

    /// The management form on one of its pages, the way `FlayerDialog` presents it.
    private static func offlineSheet(_ name: String, note: String, data: @escaping @MainActor () -> OfflineEpisodesSheetData) -> FlayerRenderSurface {
        .init(name: name, group: "dialog") { env in
            env.fixture.apply(.playing)
            let model = OfflineEpisodesSheetModel(fixture: data())
            let stage = prepareToolStage(env, size: CGSize(width: FlayerMetrics.dialogWideWidth, height: FlayerMetrics.dialogWideWidth))
            let body = RoomToolWindow(stage: stage) { OfflineEpisodesSheetBody(model: model, close: {}) }
            let hosting = FlayerDialog.hostingView(width: FlayerMetrics.dialogWideWidth, content: env.decorate(body))
            let size = hosting.fittingSize
            var built = FlayerRenderBuilt(view: hosting)
            built.size = CGSize(width: ceil(size.width), height: ceil(size.height))
            built.titled = true
            built.configureWindow = { window in
                FlayerDialog.configure(window)
                for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] { window.standardWindowButton(button)?.isHidden = true }
            }
            built.notes.append("Shown as a stand-alone panel; in the app it is a sheet on the settings or the player window. The fixture builds no offline service and reads no disk.")
            built.notes.append(note)
            return built
        }
    }

    /// The add-WebDAV form of the NAS page with the offline grant row. Offline prefetch is switched on in the fixture preferences.
    private static func offlineForm(_ name: String, address: String, on: Bool, note: String) -> FlayerRenderSurface {
        .init(name: name, group: "drives", usesWindowSize: true) { env in
            var built = drivePageStage(env) { state in
                FlayerPreferencesStore.shared.value.vodEnabled = true
                FlayerPreferencesStore.shared.value.offlinePrefetchEnabled = true
                state.seedForSnapshot(selection: nil, driveRows: driveRows(), form: .webdav,
                                      webDAVDraft: .init(name: "Home WebDAV", address: address, isPikPak: false, allowsOffline: on))
            }
            built.notes.append(note)
            return built
        }
    }

    // MARK: The title page: the "more" button and the back pill

    /// The series fixture of the detail surfaces with the episodes of season 1 known to have no chapters: three of them are enough for the
    /// episode patterns item, so the card shows the "…" button.
    private static func seriesWithoutChapters(_ title: HomeTitle) -> TitleDetailFixture {
        var fixture = FlayerRenderDetail.fixture(.series, title: title)
        let files = fixture.local.files.map { file -> TitleDetailFile in
            guard file.season == 1 else { return file }
            var technical = file.technical
            technical = TitleDetailTechnicalFacts(container: technical.container, videoCodec: technical.videoCodec, audioCodec: technical.audioCodec,
                                                  resolution: technical.resolution, audioTrackCount: technical.audioTrackCount,
                                                  subtitleTrackCount: technical.subtitleTrackCount, chapterCount: 0)
            return TitleDetailFile(id: file.id, url: file.url, title: file.title, season: file.season, seasonEnd: file.seasonEnd, episode: file.episode,
                                   episodeEnd: file.episodeEnd, episodeTitle: file.episodeTitle, isSpecial: file.isSpecial,
                                   fractionalEpisode: file.fractionalEpisode, specialTag: file.specialTag, duration: file.duration,
                                   resumePosition: file.resumePosition, watched: file.watched, lastPlayed: file.lastPlayed, technical: technical,
                                   frameThumbnailFile: file.frameThumbnailFile, alternateSources: file.alternateSources,
                                   primaryResumePosition: file.primaryResumePosition, primaryDuration: file.primaryDuration,
                                   resumeSourceIsPrimary: file.resumeSourceIsPrimary, resumeSourceDuration: file.resumeSourceDuration,
                                   placementNote: file.placementNote, manualPlacement: file.manualPlacement)
        }
        fixture.local = fixture.local.replacing(files: files, preferredFileID: fixture.local.playbackFile?.id, fileExists: { _ in true })
        return fixture
    }

    private static func moreButtonSurface(_ name: String, size: CGSize, note: String) -> FlayerRenderSurface {
        .init(name: name, group: "home", size: size) { env in
            var built = homeStage(env, .many,
                                  detail: DetailRequest(pick: FlayerRenderDetail.pick(.series), make: { seriesWithoutChapters($0) })) { _ in
                FlayerPreferencesStore.shared.value.vodEnabled = true
                FlayerPreferencesStore.shared.value.episodePatternsEnabled = true
            }
            built.notes.append(note)
            built.notes.append("The menu itself is an NSMenu and is covered by unit tests (TitleDetailToolsMenuTests); the fixture builds no offline service and no window.")
            return built
        }
    }

    static let libraryToolsTitlePage: [FlayerRenderSurface] = [
        .init(name: "title-detail-notice-unanswered", group: "home", size: CGSize(width: 1180, height: 720)) { env in
            homeStage(env, .many, detail: DetailRequest(pick: FlayerRenderDetail.pick(.film), make: { title in
                var fixture = FlayerRenderDetail.fixture(.film, title: title)
                fixture.enrichment = TitleDetailEnrichment<TMDBTitleDetails>.none(.noticeUnanswered)
                return fixture
            }))
        },
        moreButtonSurface("title-detail-more-button", size: CGSize(width: 1180, height: 720),
                          note: "A local series page with three episodes known to have no chapters: the round more button follows the play buttons of the card."),
        moreButtonSurface("title-detail-more-button-narrow", size: CGSize(width: 640, height: 720),
                          note: "The same page in the compact layout: the button follows the last button of the row."),
        .init(name: "title-detail-back-cinema", group: "home", size: CGSize(width: 1180, height: 720)) { env in
            var built = homeStage(env, .many, detail: DetailRequest(pick: FlayerRenderDetail.pick(.film), make: { FlayerRenderDetail.fixture(.film, title: $0) })) { session in
                FlayerPreferencesStore.shared.value.vodEnabled = true
                FlayerPreferencesStore.shared.value.cinemaEnabled = true
                // The page under the layer is a fixture as well: the live one would build the cinema service.
                session.snapshotCinema = CinemaPageFixture(data: CinemaPageData.make(CinemaPageInput(hasLoadedOnce: true)))
                session.ui.navigation.select(.cinema)
            }
            built.notes.append("A file page opened from the cinema page: the back pill reads the cinema's name.")
            return built
        },
    ]

    static let libraryTools: [FlayerRenderSurface] = [
        organizerDialog("organizer-checking", note: "P0: the folder is being checked; the skeleton bars have appeared.") { FileOrganizerFixture.checking() },
        organizerDialog("organizer-ineligible", note: "E0: the folder cannot be organized (unsupportedFilesystem).") { FileOrganizerFixture.ineligible() },
        organizerDialog("organizer-plan", note: "P1: six files of the sample source, two checked and renamed, one subtitle that follows its video, moving to the original folder.") { FileOrganizerFixture.plan() },
        organizerDialog("organizer-plan-invalid", note: "P1: one empty name and two files that would get the same name; the preview button is disabled.") { FileOrganizerFixture.planInvalid() },
        organizerDialog("organizer-plan-empty", note: "P1: a folder with no video or subtitle file.") { FileOrganizerFixture.planEmpty() },
        organizerDialog("organizer-plan-large-text", note: "P1 at the largest interface text size: the name fields move under the file names.", largestText: true) { FileOrganizerFixture.plan() },
        organizerDialog("organizer-preview", note: "P2: three changes, four minutes left.") { FileOrganizerFixture.preview() },
        organizerDialog("organizer-preview-new-folders", note: "P2: one change goes into a folder that will be created (the new-folder badge).") { FileOrganizerFixture.preview(newFolders: ["星环战记"]) }, // l10n-ignore
        organizerDialog("organizer-preview-expired", note: "P2: the preview ran out; the notice offers a new preview and the confirm button is disabled.") { FileOrganizerFixture.preview(expired: true) },
        organizerDialog("organizer-quarantine-preview", note: "P2': the destructive confirmation of the quarantine; Return answers with Cancel.") { FileOrganizerFixture.quarantinePreview() },
        organizerDialog("organizer-executing", note: "P3: the run is going; no button, no cancel.") { FileOrganizerFixture.executing() },
        organizerDialog("organizer-result", note: "P4: done; Undo and the quarantine entry are offered.") { FileOrganizerFixture.result() },
        organizerDialog("organizer-result-undone", note: "P4: after Undo.") { FileOrganizerFixture.result(undone: true) },
        organizerDialog("organizer-failed-unchanged", note: "P4: nothing was changed (changed).") { FileOrganizerFixture.failedUnchanged() },
        organizerDialog("organizer-recovery-needed", note: "P4: the run stopped halfway (recoveryRequired); Continue is the main button.") { FileOrganizerFixture.recoveryNeeded() },
        organizerDialog("organizer-history", note: "H: applied, in the quarantine and undone. The separate recovery picture shows the unfinished record.") { FileOrganizerFixture.history() },
        organizerDialog("organizer-history-unfinished", note: "H opened from the recovery notice: the list is scrolled to the unfinished record, which is expanded.") { FileOrganizerFixture.history(focusUnfinished: true) },
        organizerDialog("organizer-history-empty", note: "H: no records yet.") { FileOrganizerFixture.historyEmpty() },

        offlinePopover("offline-popover", note: "Granted server, the next 2 episodes, 3 episodes saved on this Mac.") { OfflinePrefetchPopoverFixture.authorized() },
        offlinePopover("offline-popover-running", note: "A run is going: episode 1 of 2 with the progress bar and Stop.") { OfflinePrefetchPopoverFixture.running() },
        offlinePopover("offline-popover-partial", note: "One episode could not be stored (not enough room); the reason is in the warning colour.") { OfflinePrefetchPopoverFixture.partial() },
        offlinePopover("offline-popover-not-allowed", note: "The server has no grant: the explanation and the way to the server settings.") { OfflinePrefetchPopoverFixture.notAllowed() },
        offlinePopover("offline-popover-unsupported", note: "The series cannot be prefetched; the reason is the backend's own text.") { OfflinePrefetchPopoverFixture.unsupported() },
        offlineSheet("offline-sheet", note: "Space, the running series, two series with a policy, three copies (pinned, plain, damaged).") { OfflineEpisodesSheetFixture.full() },
        offlineSheet("offline-sheet-empty", note: "Nothing stored and no policy: the space block and one empty state.") { OfflineEpisodesSheetFixture.empty() },
        offlineSheet("offline-sheet-delete-confirm", note: "The delete confirmation page; Return answers with Cancel.") { OfflineEpisodesSheetFixture.confirming() },
        offlineSheet("offline-sheet-unavailable", note: "The store is used by another Flayer (busy): the explanation and Retry.") { OfflineEpisodesSheetFixture.unavailable() },
        offlineForm("nas-webdav-form-offline", address: "https://dav.example.com/dav", on: true, note: "The grant row with its switch on, under the password field."),
        offlineForm("nas-webdav-form-offline-http", address: "http://dav.example.com/dav", on: false, note: "An http address: the switch is disabled and off and the note is the https warning."),
        .init(name: "settings-network-offline", group: "settings", size: CGSize(width: 640, height: 520)) { env in
            env.fixture.apply(.playing)
            let server = FlayerWebDAVServer(name: "Home WebDAV", baseURL: URL(string: "https://dav.example.com/dav")!, userName: "fixture")
            var prefs = FlayerPreferences()
            prefs.vodEnabled = true
            prefs.offlinePrefetchEnabled = true
            prefs.webDAVServers = [server]
            prefs.offlineWebDAVGrants = [server.offlineExportBinding]
            FlayerPreferencesStore.shared.value = prefs
            var built = settingsForm(env, size: CGSize(width: 640, height: 520)) { NASSettingsSection() }
            built.notes.append("The NAS section of the Network pane with one fixture WebDAV server whose offline prefetch switch is on (the caption under it is shown).")
            return built
        },
        .init(name: "drive-remove-from-cinema-confirm", group: "dialog") { env in
            env.fixture.apply(.playing)
            let hosting = FlayerDialog.hostingView(width: FlayerMetrics.driveRemoveConfirmWidth,
                                                   content: env.decorate(DriveRemoveFromCinemaConfirm(name: "雾港的回声", isFolder: true, finish: { _ in }))) // l10n-ignore
            let size = hosting.fittingSize
            var built = FlayerRenderBuilt(view: hosting)
            built.size = CGSize(width: ceil(size.width), height: ceil(size.height))
            built.titled = true
            built.configureWindow = { window in
                FlayerDialog.configure(window)
                for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] { window.standardWindowButton(button)?.isHidden = true }
            }
            built.notes.append("The destructive confirmation of removing a folder from the cinema; Return answers with Cancel. The context menu that opens it is an NSMenu and is covered by unit tests.")
            return built
        },
    ] + libraryToolsTitlePage

    static func resetLibraryTools(_ session: FlayerSession) {}
}
