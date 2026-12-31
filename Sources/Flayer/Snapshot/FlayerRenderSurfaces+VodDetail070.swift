import AppKit
import SwiftUI

/// The render registry and the offscreen tests use exactly the same models. These are all values:
/// no URL is opened, no share submitted and no discovery, cinema, source or PanSou service is needed.
enum VodDetailSample: String, CaseIterable, Sendable {
    case allOff = "vod-detail-all-off"
    case follow = "vod-detail-follow"
    case following = "vod-detail-following"
    case followChecking = "vod-detail-follow-checking"
    case followChecked = "vod-detail-follow-checked"
    case followError = "vod-detail-follow-error"
    case followPaused = "vod-detail-follow-paused"
    case followUnreadable = "vod-detail-follow-unreadable"
    case upcoming = "vod-detail-upcoming"
    case waitingPremiere = "vod-detail-waiting-premiere"
    case reasonsOpen = "vod-detail-reasons-open"
    case reasonsProbing = "vod-detail-reasons-probing"
    case reasonsEmpty = "vod-detail-reasons-empty"
    case followPreferences = "vod-follow-preferences"
    case followPreferencesText = "vod-follow-preferences-text"
    case followPreferencesUpgradeOnly = "vod-follow-preferences-upgrade-only"
    case followPreferencesError = "vod-follow-preferences-error"
    case followUnfollowDialog = "vod-follow-unfollow-dialog"
    case pansouUnconfigured = "vod-detail-pansou-unconfigured"
    case pansouSignedOut = "vod-detail-pansou-signed-out"
    case pansouLoading = "vod-detail-pansou-loading"
    case pansouSlow = "vod-detail-pansou-slow"
    case pansouResults = "vod-detail-pansou-results"
    case pansouUnsupported = "vod-detail-pansou-unsupported"
    case pansouRateLimited = "vod-detail-pansou-rate-limited"
    case pansouTruncated = "vod-detail-pansou-truncated"
    case pansouEmpty = "vod-detail-pansou-empty"
    case pansouFiltered = "vod-detail-pansou-filtered"
    case pansouKeywordInvalid = "vod-detail-pansou-keyword-invalid"
    case pansouError = "vod-detail-pansou-error"
    case pansouOffline = "vod-detail-pansou-offline"
    case pansouOfflineCached = "vod-detail-pansou-offline-cached"
    case pansouConfirming = "vod-detail-pansou-confirming"
    case pansouWatching = "vod-detail-pansou-watching"
    case pansouNotWatching = "vod-detail-pansou-not-watching"
    case pansouCandidates = "vod-detail-pansou-candidates"
    case pansouConfirmed = "vod-detail-pansou-confirmed"
    case pansouStopped = "vod-detail-pansou-stopped"
    case pansouFailed = "vod-detail-pansou-failed"
    case followNarrow520 = "vod-detail-follow-narrow-520"
    case pansouNarrow520 = "vod-detail-pansou-narrow-520"
    case pansouSaveIdle = "vod-detail-pansou-save-idle"
    case pansouSaveChecking = "vod-detail-pansou-save-checking"
    case pansouSaveDisabled = "vod-detail-pansou-save-disabled"
    case pansouSaveUnavailable = "vod-detail-pansou-save-unavailable"
    case pansouSaveRefused = "vod-detail-pansou-save-refused"
    case pansouSaveSaving = "vod-detail-pansou-save-saving"
    case pansouSaveSaved = "vod-detail-pansou-save-saved"
    case pansouSaveSavedList = "vod-detail-pansou-save-saved-list"
    case pansouSaveSavedPartial = "vod-detail-pansou-save-saved-partial"
    case pansouSaveNoFiles = "vod-detail-pansou-save-no-files"
    case pansouSaveUnknown = "vod-detail-pansou-save-unknown"
    case pansouSavePlayBlocked = "vod-detail-pansou-save-play-blocked"
    case pansouSaveNarrow520 = "vod-detail-pansou-save-narrow-520"
    case pansouSaveConfirm = "vod-pansou-save-confirm"
    case pansouSaveConfirmNotes = "vod-pansou-save-confirm-notes"
    case pansouSaveFolder = "vod-pansou-save-folder"
    case pansouSaveFolderLoading = "vod-pansou-save-folder-loading"
    case pansouSaveFolderEmpty = "vod-pansou-save-folder-empty"
    case pansouSaveFolderError = "vod-pansou-save-folder-error"
    case pansouSaveFolderNew = "vod-pansou-save-folder-new"
    case pansouSavePasscode = "vod-pansou-save-passcode"
    case pansouSavePasscodeWrong = "vod-pansou-save-passcode-wrong"
    case pansouSaveOpening = "vod-detail-pansou-save-opening"
    case filmHalfWatched = "vod-detail-film-half-watched"
    case episodes240 = "vod-detail-episodes-240"
    case episodes1200 = "vod-detail-episodes-1200"
    case episodesNamed = "vod-detail-episodes-named"
    case linesFailed = "vod-detail-lines-failed"

    @MainActor var size: CGSize {
        switch self {
        case .followNarrow520, .pansouNarrow520, .pansouSaveNarrow520: return CGSize(width: 520, height: 1500)
        case .followPreferences: return CGSize(width: 340, height: 380)
        case .followPreferencesText: return CGSize(width: 340, height: 300)
        case .followPreferencesUpgradeOnly: return CGSize(width: 340, height: 200)
        case .followPreferencesError: return CGSize(width: 340, height: 460)
        case .followUnfollowDialog: return CGSize(width: FlayerMetrics.dialogWidth, height: 220)
        case .pansouSaveConfirm, .pansouSaveConfirmNotes, .pansouSaveFolder, .pansouSaveFolderLoading, .pansouSaveFolderEmpty, .pansouSaveFolderError, .pansouSaveFolderNew, .pansouSavePasscode, .pansouSavePasscodeWrong: return CGSize(width: FlayerMetrics.dialogWidth, height: 620)
        default: return CGSize(width: 1180, height: 1200)
        }
    }

    enum Presentation {
        case detail(VodDetailFixture)
        case panel(AnyView)
        /// A dialog of the given width.
        case window(CGFloat, AnyView)
    }

    @MainActor func presentation() -> Presentation {
        switch self {
        case .followPreferences, .followPreferencesText, .followPreferencesUpgradeOnly, .followPreferencesError:
            let form = VodFollowPreferencesPopover(model: VodDetailExamples.preferences(self), apply: { _ in })
            return .panel(AnyView(form))
        case .followUnfollowDialog:
            let dialog = VodUnfollowDialogContent(name: "时轨之门", onCancel: {}, onConfirm: {})  // l10n-ignore
            return .panel(AnyView(dialog))
        case .pansouSaveConfirm, .pansouSaveConfirmNotes, .pansouSaveFolder, .pansouSaveFolderLoading, .pansouSaveFolderEmpty, .pansouSaveFolderError, .pansouSaveFolderNew, .pansouSavePasscode, .pansouSavePasscodeWrong:
            let window = VodPanSouSaveSamples.window(self)
            return .window(window.width, window.view)
        default: return .detail(VodDetailExamples.detail(self))
        }
    }

    fileprivate var notes: [String] {
        switch self {
        case .followPreferencesText, .pansouResults, .pansouFiltered, .pansouKeywordInvalid:
            return ["The field contents are fixture values. AppKit field text may not be drawn by offscreen capture."]
        case .upcoming, .waitingPremiere:
            return ["No episodes or playable lines; the card does not display an inferred kind."]
        case .pansouTruncated:
            return ["Four representative rows keep the actual 50-result limit explanation visible. The shorter list belongs only to the picture."]
        case .following, .followNarrow520, .followPreferences:
            return ["The system menu is closed. Only its button is shown."]
        default: return []
        }
    }
}

extension FlayerRenderSurfaces {
    static let vodDetail070: [FlayerRenderSurface] = VodDetailSample.allCases.map { sample in
        FlayerRenderSurface(name: sample.rawValue, group: "vod", size: sample.size, usesWindowSize: sample.size.width == 1180) { env in
            var built: FlayerRenderBuilt
            switch sample.presentation() {
            case .detail(var fixture):
                fixture.ownRow = true
                built = homeStage(env, .many) { [fixture] session in
                    FlayerPreferencesStore.shared.value.vodEnabled = true
                    session.snapshotVodDetail = fixture
                    session.ui.navigation.select(.vod)
                }
            case .panel(let view):
                if sample == .followUnfollowDialog {
                    built = dialog(env) { view }
                } else {
                    let card = view.background(FlayerPalette.Surface.background).flayerTextScaleRoot()
                    let hosting = NSHostingView(rootView: env.decorate(card.flayerHostedRoot()))
                    let size = hosting.fittingSize
                    built = FlayerRenderBuilt(view: hosting)
                    built.size = CGSize(width: ceil(size.width), height: ceil(size.height))
                    built.titled = false
                    built.notes.append("Popover content drawn on its own, without the system arrow.")
                }
            case .window(let width, let view):
                built = dialog(env, width: width) { view }
            }
            built.notes += sample.notes
            return built
        }
    }

    static func resetVodDetail070(_ session: FlayerSession) { session.snapshotVodDetail = nil }
}

@MainActor private enum VodDetailExamples {
    // Mirror the existing private vod-detail-series values; that surface is the independent all-off pixel reference.
    private static func vodSource(_ name: String, _ host: String) -> VodSource {
        VodSource(name: name, baseURL: URL(string: "https://\(host).example.invalid")!, enabled: true)
    }

    private static let vodA = vodSource("示例源 A", "a"), vodB = vodSource("示例源 B", "b"), vodC = vodSource("示例源 C", "c")  // l10n-ignore

    /// A line with no name of its own, so the interface names it 线路 n; every episode is labelled by its number.
    private static func vodLine(_ index: Int, episodes: Int) -> VodPlayLine {
        VodPlayLine(index: index, name: "", episodes: (1...max(episodes, 1)).map { number in
            VodEpisode(number: number, label: "\(number)", streamURL: URL(string: "https://v.example.invalid/\(index)/\(number).m3u8")!)
        })
    }

    private static func vodOffer(_ source: VodSource, _ name: String, year: Int?, lines: [VodPlayLine], overview: String? = nil) -> VodOffer {
        VodOffer(source: source, vodID: "\(name)-\(source.name)", title: name, year: year, remarks: nil, overview: overview,
                 lines: lines, detailLoaded: true)
    }

    private static func vodSelection(_ offer: VodOffer, _ line: VodPlayLine) -> VodLineSelection {
        VodDetailRules.selection(offer, line)
    }

    /// A finished probe. The declared bitrate is chosen so that the speed reads as `ratio` times it (>= 1.5 smooth, 1.0 to 1.5 may buffer).
    private static func vodProbe(_ offer: VodOffer, _ line: VodPlayLine, height: Int? = 1080, speed: Double? = 5_800_000, ratio: Double? = 3,
                                 failure: VodProbeFailure? = nil) -> (VodLineSelection, VodLineProbeResult) {
        let selection = vodSelection(offer, line)
        let bandwidth: Int? = {
            guard let speed, let ratio, ratio > 0 else { return nil }
            return Int(speed * 8 / ratio)
        }()
        return (selection, VodLineProbeResult(selection: selection, playable: failure == nil, episodeCount: line.episodes.count,
                                              resolutionHeight: height, bandwidthBitsPerSecond: bandwidth, measuredBytesPerSecond: speed,
                                              failure: failure))
    }

    private static let vodOverview = "一座城市的钟声每晚响起十二下，只有一位修表匠知道，第十三下藏着通往昨天的门。他带着一只坏掉的怀表，踏上了寻找第一声钟响的旅程。"  // l10n-ignore

    private static func vodPoster(_ seed: Int) -> NSImage {
        FlayerRenderImages.poster(seed: seed, size: NSSize(width: 368, height: 552), playMark: false)
    }

    /// 时轨之门, 24 episodes, 1-4 watched and 5 stopped at 40 %. Lines: A 1 (1080p, smooth), A 2 (720p, may buffer), B 1 (still being measured),
    /// C 1 (does not open). With `unavailable` the title was opened from a remembered item of 示例源 B, which is deleted: only A and C remain.
    private static func vodSeries(unavailable: Bool = false) -> VodDetailFixture {
        let a1 = vodLine(0, episodes: 24), a2 = vodLine(1, episodes: 24), b1 = vodLine(0, episodes: 24), c1 = vodLine(0, episodes: 24)
        let offerA = vodOffer(vodA, "时轨之门", year: 2024, lines: [a1, a2], overview: vodOverview)  // l10n-ignore
        let offerB = vodOffer(vodB, "时轨之门", year: 2024, lines: [b1], overview: vodOverview)  // l10n-ignore
        let offerC = vodOffer(vodC, "时轨之门", year: 2024, lines: [c1])  // l10n-ignore
        let offers = unavailable ? [offerA, offerC] : [offerA, offerB, offerC]
        let title0 = VodTitle(id: "m:时轨之门", titleKey: "k-时轨之门", title: "时轨之门", year: 2024, remarks: "全 24 集", offers: offers)  // l10n-ignore
        var title = title0
        title.overview = vodOverview
        var data = VodDetailData(title: title)
        for (offer, line, height, speed, ratio, failure) in [(offerA, a1, 1080, 5_800_000.0, 3.0, nil), (offerA, a2, 720, 2_100_000.0, 1.25, nil),
                                                             (offerC, c1, nil, nil, nil, VodProbeFailure.timeout)] as [(VodOffer, VodPlayLine, Int?, Double?, Double?, VodProbeFailure?)] {
            let probe = vodProbe(offer, line, height: height, speed: speed, ratio: ratio, failure: failure)
            data.probes[probe.0] = probe.1
        }
        data.isProbing = !unavailable
        data.chosen = vodSelection(offerA, a1)
        var summary = VodTitleWatchSummary.empty
        summary.watchedEpisodes = Set(1...4)
        summary.progressByEpisode = [5: 0.4]
        summary.resumeEpisode = 5
        summary.resumePosition = 560
        data.watch = summary
        if unavailable { data.origin = VodRememberedOrigin(sourceID: vodB.id, sourceName: vodB.name) }
        return VodDetailFixture(data: data, poster: vodPoster(3))
    }

    static func preferences(_ sample: VodDetailSample) -> VodFollowPreferencesModel {
        let text = sample == .followPreferencesText
        let selected = VodFollowPreferences(preferredSourceID: vodA.id, preferredLine: text ? "HD" : nil, minimumHeight: 1080, allowUpgrade: true)
        return .init(current: selected, showsChoices: sample != .followPreferencesUpgradeOnly, showsUpgrade: !text,
                     sources: [vodA, vodB].map { .init(id: $0.id, name: $0.name) }, lineNames: text ? nil : ["HD", "4K"],
                     failure: sample == .followPreferencesError ? VodFollowPreferencesRules.failureText(.storage) : nil)
    }

    /// A film, a very long series, one whose episodes have names, and a title no line of which opens.
    private static func special(_ sample: VodDetailSample) -> VodDetailFixture? {
        var fixture: VodDetailFixture
        switch sample {
        case .filmHalfWatched:
            let name = "星环战记", line = vodLine(0, episodes: 1), other = vodLine(1, episodes: 1)  // l10n-ignore
            let offer = vodOffer(vodA, name, year: 2021, lines: [line, other], overview: vodOverview)
            var data = VodDetailData(title: .init(id: "m-film", titleKey: "film", title: name, year: 2021, offers: [offer]))
            data.title.overview = vodOverview
            for (line, height, speed) in [(line, 2160, 9_400_000.0), (other, 1080, 1_900_000.0)] {
                let probe = vodProbe(offer, line, height: height, speed: speed, ratio: line.index == 0 ? 3 : 0.7)
                data.probes[probe.0] = probe.1
            }
            data.chosen = vodSelection(offer, line)
            data.watch.progressByEpisode = [0: 0.34]
            data.watch.resumeEpisode = 0
            data.watch.resumePosition = 2_760
            fixture = VodDetailFixture(data: data, poster: vodPoster(5))
        case .episodes240, .episodes1200, .episodesNamed:
            let name = "雾港的回声", count = sample == .episodes240 ? 240 : sample == .episodes1200 ? 1_200 : 14  // l10n-ignore
            var line = vodLine(0, episodes: count)
            if sample == .episodesNamed {
                let names = ["先导预告", "幕后特辑：雾中的钟楼", "2024-03-02", "番外 上", "番外 下"]  // l10n-ignore
                line = VodPlayLine(index: 0, name: "", episodes: line.episodes.map { episode in
                    let label = episode.number > 9 ? names[episode.number - 10] : episode.label
                    return VodEpisode(number: episode.number, label: label, streamURL: episode.streamURL)
                })
            }
            let offer = vodOffer(vodA, name, year: 2023, lines: [line], overview: vodOverview)
            var data = VodDetailData(title: .init(id: "m-long", titleKey: "long", title: name, year: 2023, offers: [offer]))
            data.title.overview = vodOverview
            let probe = vodProbe(offer, line)
            data.probes[probe.0] = probe.1
            data.chosen = vodSelection(offer, line)
            let last = sample == .episodes240 ? 126 : sample == .episodes1200 ? 1_126 : 4
            data.watch.watchedEpisodes = Set(1...last)
            data.watch.progressByEpisode = [last + 1: 0.4]
            data.watch.resumeEpisode = last + 1
            data.watch.resumePosition = 560
            fixture = VodDetailFixture(data: data, poster: vodPoster(7))
        case .linesFailed:
            fixture = vodSeries()
            for (index, selection) in VodDetailRules.allSelections(fixture.data.title).enumerated() {
                let reasons: [VodProbeFailure] = [.timeout, .unreachable, .notVideo]
                fixture.data.probes[selection] = VodLineProbeResult(selection: selection, playable: false, episodeCount: 24, failure: reasons[index % reasons.count])
            }
            fixture.data.isProbing = false
            fixture.data.chosen = nil
            fixture.data.otherEnabledSourceCount = 3
        default: return nil
        }
        return fixture
    }

    static func detail(_ sample: VodDetailSample) -> VodDetailFixture {
        var fixture = vodSeries()
        if sample == .allOff { return fixture }
        if let special = special(sample) { return special }
        fixture.data.isProbing = false
        if sample == .upcoming || sample == .waitingPremiere {
            let name = "晴空物语"  // l10n-ignore
            let offer = vodOffer(vodA, name, year: nil, lines: [])
            fixture = VodDetailFixture(data: .init(title: .init(id: "m-upcoming", titleKey: "upcoming", title: name, year: nil, offers: [offer])),
                                       poster: vodPoster(5))
            let waiting = sample == .waitingPremiere
            fixture.data.follow = .init(kind: waiting ? .waitingPremiere : .offerUpcoming, recordID: waiting ? UUID() : nil,
                                        titleName: name, showsPreferencesItem: waiting)
            return fixture
        }
        if sample.rawValue.hasPrefix("vod-detail-pansou-") {
            fixture.data.showsPanSouTab = true
            fixture.tab = .panSou
            var panSou = cloud(sample, query: fixture.data.title.title)
            if sample.rawValue.hasPrefix("vod-detail-pansou-save-") {
                VodPanSouSaveSamples.tab(sample, into: &panSou, query: fixture.data.title.title)
            }
            fixture.panSou = panSou
            return fixture
        }
        if sample.rawValue.hasPrefix("vod-detail-follow") {
            let following = sample != .follow && sample != .followUnreadable
            var follow = VodFollowButtonModel(kind: following ? .following : .follow, recordID: following ? UUID() : nil,
                                               titleName: fixture.data.title.title, watchedThrough: following ? 4 : 0,
                                               isPaused: sample == .followPaused, isChecking: sample == .followChecking,
                                               showsPreferencesItem: following, isUnreadable: sample == .followUnreadable)
            if sample == .followChecked { follow.note = .checked(newEpisodes: [5, 6]) }
            if sample == .followError { follow.note = .checkFailed(.unavailable) }
            fixture.data.follow = follow
            fixture.followPreferences = preferences(.followPreferences)
            if sample == .following || sample == .followNarrow520 { fixture.data.inCinema = true }
            if sample == .follow { fixture.data.inCinema = false }
        }
        if sample == .follow || sample == .followNarrow520 { fixture.data.showsPanSouTab = true }
        if sample == .follow || sample == .followNarrow520 || sample.rawValue.hasPrefix("vod-detail-reasons-") {
            setReasons(&fixture, sample: sample)
        }
        return fixture
    }

    private static func setReasons(_ fixture: inout VodDetailFixture, sample: VodDetailSample) {
        fixture.reasonsExpanded = sample != .follow
        if sample == .reasonsEmpty {
            fixture.data.reasons = []
            return
        }
        let now = Date()
        var healthy = VodSourceHealth(), paused = VodSourceHealth()
        // One earlier failure keeps the displayed rate at 96%; a subsequent recovery clears the consecutive-failure warning.
        healthy.record(.timeout, at: now.addingTimeInterval(-60))
        for _ in 0..<24 { healthy.record(nil, at: now) }
        for _ in 0..<3 { paused.record(.timeout, at: now) }
        fixture.data.sourceHealth = [vodA.id: healthy, vodB.id: paused]
        fixture.data.thresholds = .init(minimumHeight: 1080, minimumBitrate: 0)
        let offers = fixture.data.title.offers
        let probing = sample == .reasonsProbing
        fixture.data.isProbing = probing
        func row(_ source: VodSource, _ index: Int?, _ reason: VodLineReason, _ rank: Int? = nil) -> VodLineDecision {
            let line: VodLineSelection? = index.flatMap { number in
                guard let offer = offers.first(where: { $0.source.id == source.id }) else { return nil }
                return offer.lines.first { $0.index == number }.map { vodSelection(offer, $0) }
            }
            return .init(sourceID: source.id, line: line, eligible: rank != nil, reason: reason, rank: rank,
                         rankScorePercent: rank == 1 ? 100 : 75, healthPercent: source.id == vodA.id ? 96 : 0,
                         resolutionHeight: rank != nil ? 1080 : reason == .lowResolution ? 720 : nil,
                         bitrate: rank != nil ? 4_200_000 : nil, episodeCount: rank != nil ? 24 : 0,
                         fluencyBand: rank == nil ? nil : VodFluencyRating.smooth.rawValue)
        }
        let d = vodSource("示例源 D", "d"), e = vodSource("示例源 E", "e")  // l10n-ignore
        fixture.data.reasonSourceNames = [d.id: d.name, e.id: e.name]
        fixture.data.reasons = [
            row(vodA, 0, .chosen, 1), row(d, nil, .lowerRank, 2), row(vodC, 0, probing ? .unprobed : .timeout),
            row(e, nil, .missingEpisode), row(vodA, 1, .lowResolution), row(vodB, nil, .cooldown)
        ]
    }

    private static func cloud(_ sample: VodDetailSample, query: String) -> VodPanSouTabData {
        var data = VodPanSouTabData(query: query, phase: .results)
        switch sample {
        case .pansouUnconfigured: data.phase = .unconfigured
        case .pansouSignedOut: data.phase = .signedOut
        case .pansouLoading, .pansouSlow:
            data.phase = .searching(slow: sample == .pansouSlow)
            data.showSkeleton = true
        case .pansouEmpty: data.phase = .empty(filtered: false, hiddenCount: nil)
        case .pansouFiltered:
            data.include = "4K"
            data.phase = .empty(filtered: true, hiddenCount: 8)
        case .pansouKeywordInvalid:
            data.include = (1...13).map(String.init).joined(separator: " ")
            data.includeError = VodPanSouRules.issue(data.include)
        case .pansouError: data.phase = .failed(VodPanSouRules.presentation(.server(502)))
        case .pansouOffline: data.phase = .offline
        case .pansouOfflineCached: data.offlineWithResults = true
        case .pansouUnsupported: data.checkUnsupported = true
        case .pansouRateLimited: data.checkRateLimited = true
        case .pansouTruncated: data.truncated = true
        case .pansouResults: data.include = "HD"; data.exclude = "SD"
        default: break
        }
        if data.phase != .results { return data }
        let states: [VodPanSouValidity?] = [.ok, .bad, .locked, .uncertain, nil, .ok, nil, .ok]
        let sizes = ["2.1 GB", "1.2 GB", "960 MB", "1.4 GB"]
        // Keep the real truncation state and its after-list explanation without pushing it below this fixture's viewport.
        for index in 0..<(data.truncated ? 4 : 8) {
            let state = states[index % states.count]
            let hasCode = index == 2 || index == 5
            let size = sizes[index % sizes.count]
            let detail = hasCode ? FL("含提取码") + " · " + size : size
            let row = VodPanSouRowModel(id: URL(fileURLWithPath: "/fixture/\(index)"), title: "\(query) · HD \(index + 1)",
                                        detail: detail, validity: data.checkUnsupported || data.checkRateLimited ? nil : state,
                                        isChecking: index == 4 && sample == .pansouResults, phase: .idle)
            data.rows.append(row)
        }
        switch sample {
        case .pansouConfirming: data.rows[0].phase = .confirming
        case .pansouWatching: data.rows[0].phase = .watching
        case .pansouNotWatching: data.rows[0].phase = .notWatching
        case .pansouCandidates, .pansouNarrow520:
            let first = VodPanSouCandidate(id: UUID(), name: "\(query) · 05.mkv", detail: "HD · 2.1 GB")
            let second = VodPanSouCandidate(id: UUID(), name: "\(query) · 06.mkv", detail: "HD · 2.3 GB")
            data.rows[0].phase = .candidates([first, second])
        case .pansouConfirmed: data.rows[0].phase = .confirmed(name: "\(query) · 05.mkv")
        case .pansouStopped: data.rows[0].phase = .stopped
        case .pansouFailed: data.rows[0].phase = .failed(FL("没有找到能保存分享链接的网盘软件"))
        default: break
        }
        return data
    }
}
