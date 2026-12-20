import Foundation

/// What the 影视 playback is keeping for the one-key undo: the skip whose window is open, and what a clear or a removal of skip points
/// replaced. Lives in the session's slots (a reference, so reading it observes nothing; the views read `ui.actionNotice`).
@MainActor final class VodPlayerPendingUndo {
    enum MarkerUndo: Equatable { case clear, remove }
    var skip: (id: UUID, kind: VodSkipKind)?
    var marker: (noticeID: UUID, kind: MarkerUndo)?
    /// The picture renderer sets the 影视 state of the window by hand: nothing may read the backend (and so build it) for such a window.
    var isFixture = false
    /// What a fixture says of the live stream (`isBehindLiveEdge`, `isReturningToLive` of the coordinator, which no fixture can set).
    var liveState: (behind: Bool, returning: Bool)?
}

private let vodPendingUndoKey = FlayerSessionSlotKey<VodPlayerPendingUndo>("playerChrome.pendingUndo")

/// What makes the player's per-item observer run again: another item, the item becoming ready, another address, another line promotion.
struct VodPlaybackObserverKey: Equatable {
    var identity: UInt64?
    var ready: Bool
    var url: URL?
    var promotion: VodLinePromotion?
}

/// Whether the line promotion of the backend is a notice now (spec-player 4.6). The backend's signal can be read many times in one
/// playback; the notice is shown once per playback (`announced`).
enum VodUpgradeNoticeRules {
    static func notice(promotion: VodLinePromotion?, itemTitleKey: String?, itemEpisode: Int, announced: VodLinePromotion?,
                       allows: (VodFeature) -> Bool) -> VodLinePromotion? {
        guard allows(.subscriptionUpgrades), let promotion else { return nil }
        guard promotion.titleKey == itemTitleKey, promotion.episode == itemEpisode else { return nil }
        guard promotion != announced else { return nil }
        return promotion
    }

    /// 已改用更清晰的线路：源名 · 线路名 (the line alone when the source is not known; the height is not part of it).
    static func text(for promotion: VodLinePromotion, sourceName: String?) -> String {
        let line = sourceName.map { VodLineMenuRules.nameText(VodLineName(source: $0, line: promotion.lineName)) } ?? promotion.lineName
        return text(menuLabel: line)
    }

    static func text(menuLabel: String) -> String {
        let sentence = FL("已改用更清晰的线路：\(verbatim: "")").trimmingCharacters(in: .whitespaces)
        return sentence + "\n" + FlayerActionNoticeData.spokenText(menuLabel)
    }
}

/// The 影视 playback's events and what the menus, the chrome and the inspector ask of it. The one receiver of the backend's events is
/// `handleVodPlayerEvent` (wired once in `FlayerSession.vodPlayback`).
extension FlayerSession {
    var vodPendingUndo: VodPlayerPendingUndo { slots.value(for: vodPendingUndoKey, orInsert: { VodPlayerPendingUndo() }) }

    /// The window is a fixture of the picture renderer: its 影视 state is set by hand and the backend is never built for it.
    var isVodFixture: Bool { vodPendingUndo.isFixture || snapshotVodLineMenu != nil }

    /// The address of what plays: the original source (a 影视 item keeps its own address there), else the media's.
    private var vodPlaybackURL: URL? { controller.originalSource?.url ?? model.media?.sourceURL }

    /// The stable identity of the 影视 item that plays; nil for anything else.
    private var vodStableIdentity: VodStableIdentity? { vodPlaybackURL.flatMap { VodURLCodec.decode($0) } }

    private var allowsVodSettings: FlayerPreferences { (attachedPreferences ?? FlayerPreferencesStore.shared).value }

    /// Whether a player feature of the 影视 playback is on, as the backend would answer. A fixture of the picture renderer answers from
    /// the settings alone, so the backend is never built for it.
    func allowsVodPlayer(_ feature: VodPlayerFeature) -> Bool {
        if isVodFixture { return allowsVodSettings.allowsVod(feature.appFeature) }
        return vodPlayback.enabled(feature)
    }

    /// The skip points the scrubber's band draws: none unless the playing item has them and the skip-point switches are on right now.
    var vodSkipBandMarkers: VodSkipPoints? {
        guard let markers = ui.vodPlayback.markers, allowsVodPlayer(.skipPoints) else { return nil }
        return markers
    }

    /// The number of the next episode the ended card names: nil unless it is known and the auto-next switches are on right now.
    var vodEndedNextEpisodeNumber: Int? {
        guard let number = ui.vodPlayback.nextEpisodeNumber, allowsVodPlayer(.autoNextEpisode) else { return nil }
        return number
    }

    // MARK: Events

    /// The event of the 影视 playback backend.
    func handleVodPlayerEvent(_ event: VodPlayerEvent) {
        switch event {
        case .editedPlaylist(let skipped):
            ui.vodPlayback.adStatus = .skipped(skipped)
            if skipped > 0, vodPlayback.enabled(.hlsEdits) { ui.showOSD(FL("已跳过 \(skipped) 个广告片段"), symbol: "scissors") }
        case .hlsNotApplied(let reason):
            ui.vodPlayback.adStatus = .notApplied(reason)
        case .skipRequested:
            break
        case .skipUndoAvailable(let undo):
            showSkipUndo(undo)
        case .skipUndoEnded(let id):
            if vodPendingUndo.skip?.id == id { vodPendingUndo.skip = nil }
            if case .undoSkip(let noticeID)? = ui.actionNotice?.action, noticeID == id { ui.dismissActionNotice() }
        case .advanced:
            ui.vodPlayback.nextEpisodeNumber = nil
        case .profileError(let error):
            guard ui.vodPlayback.profileError == nil else { return }
            ui.vodPlayback.profileError = error
            ui.showOSD(VodPlayerErrorText.message(error, context: .playback), symbol: "exclamationmark.triangle")
        case .animeSelection:
            ui.vodPlayback.revision &+= 1
        }
    }

    /// 已跳过片头 / 片尾 / 片中段 with 撤销, for the window the backend keeps open.
    private func showSkipUndo(_ undo: VodSkipUndo) {
        let markers = (try? vodPlayback.profiles.markers(for: undo.titleKey)) ?? ui.vodPlayback.markers ?? VodSkipPoints()
        let kind = VodSkipRules.kind(from: undo.from, to: undo.to, isTerminal: undo.isTerminal, markers: markers, sourceDuration: model.duration)
        vodPendingUndo.skip = (undo.id, kind)
        ui.showActionNotice(FlayerActionNoticeItem(
            symbol: "forward.end", text: VodSkipRules.skippedText(kind), actionTitle: FL("撤销"), action: .undoSkip(undo.id),
            deadline: Date().addingTimeInterval(undo.windowSeconds), pausesOnHover: false))
    }

    // MARK: The playing item

    /// The next episode after the 影视 item at `url`, when auto-next is on and that item is still the one playing. The number is kept for
    /// the end card.
    func resolveVodNextEpisode(_ url: URL) async -> VodNextEpisode? {
        guard let id = VodURLCodec.decode(url) else { return nil }
        let next = await vod.nextEpisode(after: id, currentURL: url, allowed: { [weak self] in
            self?.vodPlayback.enabled(.autoNextEpisode) == true && self?.controller.originalSource?.url == url
        })
        if controller.originalSource?.url == url, ui.vodPlayback.nextEpisodeNumber != next?.number { ui.vodPlayback.nextEpisodeNumber = next?.number }
        return next
    }

    /// The line promotion of the backend, read only while a 影视 item plays (reading it elsewhere would build the backend for nothing).
    var observedVodLinePromotion: VodLinePromotion? {
        guard !isVodFixture, allowsVodSettings.vodEnabled, let url = vodPlaybackURL, VodURLCodec.isVodURL(url) else { return nil }
        return vodPlayback.currentLinePromotion
    }

    /// The playing item changed (or became ready, or the line promotion changed): the per-item facts of the 影视 playback are read again.
    func vodPlaybackItemChanged() {
        noteVodPlaybackItem(url: vodPlaybackURL, identity: controller.item.identity, isReady: controller.item.stage == .ready)
    }

    /// `vodPlaybackItemChanged` for an item described by its address, its identity and whether it is ready.
    func noteVodPlaybackItem(url: URL?, identity: UInt64?, isReady: Bool) {
        guard !isVodFixture else { return }
        guard let url, let stable = VodURLCodec.decode(url) else {
            if ui.vodPlayback != FlayerVodPlaybackUIState() { ui.vodPlayback = FlayerVodPlaybackUIState() }
            vodPendingUndo.skip = nil
            if ui.actionNotice != nil { ui.dismissActionNotice() }
            return
        }
        if identity != ui.vodPlayback.itemIdentity || ui.vodPlayback.titleKey != stable.titleKey
            || ui.vodPlayback.episodeNumber != stable.episodeNumber {
            // Another item: what was noted about the last one goes (the ad status, an error, a mid-roll start, the speed hint, the
            // announced promotion), and the next episode is unknown again.
            var fresh = FlayerVodPlaybackUIState()
            fresh.linePanelShowsReasons = ui.vodPlayback.linePanelShowsReasons
            fresh.revision = ui.vodPlayback.revision
            ui.vodPlayback = fresh
            vodPendingUndo.skip = nil
            // The notice (undo a skip, a clearer line) was about the last item; what the new item announces is shown below.
            if ui.actionNotice != nil { ui.dismissActionNotice() }
        }
        if ui.vodPlayback.itemIdentity != identity { ui.vodPlayback.itemIdentity = identity }
        if ui.vodPlayback.titleKey != stable.titleKey { ui.vodPlayback.titleKey = stable.titleKey }
        if ui.vodPlayback.episodeNumber != stable.episodeNumber { ui.vodPlayback.episodeNumber = stable.episodeNumber }
        refreshVodSkipMarkers(titleKey: stable.titleKey)
        if isReady { announceSeriesRateIfNeeded() }
        announceLinePromotionIfNeeded(observedVodLinePromotion)
    }

    /// 按本剧习惯：1.5× once per item, when the series has a speed of its own.
    private func announceSeriesRateIfNeeded() {
        guard !ui.vodPlayback.didAnnounceRate else { return }
        ui.vodPlayback.didAnnounceRate = true
        guard vodPlayback.enabled(.seriesRate), ui.vodPlayback.episodeNumber > 0, let key = ui.vodPlayback.titleKey,
              let stored = try? vodPlayback.profiles.rate(for: key), abs(stored - 1) > 0.001 else { return }
        ui.showOSD(FL("按本剧习惯：\(FlayerFormat.rate(stored))"), symbol: "speedometer")
    }

    /// 已改用更清晰的线路 once per playback, when the backend says the follow-up recommendation changed the line.
    func announceLinePromotionIfNeeded(_ signal: VodLinePromotion?) {
        let prefs = allowsVodSettings
        guard let promotion = VodUpgradeNoticeRules.notice(
            promotion: signal, itemTitleKey: ui.vodPlayback.titleKey, itemEpisode: ui.vodPlayback.episodeNumber,
            announced: ui.vodPlayback.announcedPromotion, allows: { prefs.allowsVod($0) }) else { return }
        ui.vodPlayback.announcedPromotion = promotion
        let sourceName = hasVodLoaded ? vod.sources.first { $0.id == promotion.sourceID }?.name : nil
        ui.showActionNotice(FlayerActionNoticeItem(
            symbol: "sparkles", text: VodUpgradeNoticeRules.text(for: promotion, sourceName: sourceName), actionTitle: FL("线路…"),
            action: .openLinePanel, deadline: Date().addingTimeInterval(FlayerMotion.actionNoticeUpgradeDuration), pausesOnHover: true))
    }

    // MARK: Skip points

    /// Reads the skip points of the playing title into `ui.vodPlayback.markers`.
    func refreshVodSkipMarkers() { refreshVodSkipMarkers(titleKey: ui.vodPlayback.titleKey ?? vodStableIdentity?.titleKey) }

    private func refreshVodSkipMarkers(titleKey: String?) {
        var next = ui.vodPlayback
        guard let titleKey else {
            next.markers = nil
            next.markersUnreadable = false
            if next != ui.vodPlayback { ui.vodPlayback = next }
            return
        }
        next.isPersistent = vodPlayback.profiles.isPersistent
        if vodPlayback.enabled(.skipPoints) {
            do {
                next.markers = try vodPlayback.profiles.markers(for: titleKey)
                next.markersUnreadable = false
            } catch {
                next.markers = nil
                next.markersUnreadable = true
            }
        } else {
            next.markers = nil
            next.markersUnreadable = false
        }
        if !vodPlayback.enabled(.midrollSkips) { next.midrollDraftStart = nil }
        if next != ui.vodPlayback { ui.vodPlayback = next }
    }

    func vodSkipMenuState() -> VodSkipMenuState {
        let isVod = VodLineMenuRules.isVodPlayback(url: model.media?.sourceURL)
        let state = ui.vodPlayback
        return VodSkipRules.menuState(
            isPresent: isVod && allowsVodPlayer(.skipPoints), showsMidroll: isVod && allowsVodPlayer(.midrollSkips),
            stageReady: controller.item.stage == .ready, canSeek: model.capabilities.canSeek, hasDuration: model.duration != nil,
            titleKey: state.titleKey, episodeNumber: state.episodeNumber, markers: state.markers, markersUnreadable: state.markersUnreadable,
            draft: state.midrollDraftStart)
    }

    /// The menu or the inspector marks the playing position as a skip point (or the start or end of a mid-roll segment).
    func markVodSkip(_ mark: VodSkipMark) {
        let menu = vodSkipMenuState()
        let isMidroll = mark == .midrollStart || mark == .midrollEnd
        guard menu.isPresent, !isMidroll || menu.showsMidroll, let key = ui.vodPlayback.titleKey else { return }
        let position = model.position
        let current: VodSkipPoints
        do { current = try vodPlayback.profiles.markers(for: key) } catch {
            ui.vodPlayback.markersUnreadable = true
            ui.showOSD(VodPlayerErrorText.message((error as? VodPlayerError) ?? .storageUnavailable, context: .markers), symbol: "exclamationmark.triangle")
            return
        }
        let draft = ui.vodPlayback.midrollDraftStart
        switch VodSkipRules.apply(mark, at: position, to: current, draft: draft, canMark: menu.canMark) {
        case .failure(let error):
            ui.showOSD(VodSkipRules.message(error), symbol: "exclamationmark.triangle")
        case .success(.draft(let start)):
            ui.vodPlayback.midrollDraftStart = start
            ui.showOSD(rememberedText(.midrollStart, at: start, start: nil, persistent: true), symbol: "forward.end")
        case .success(.write(let points)):
            do { try vodPlayback.profiles.setMarkers(points, for: key) } catch {
                ui.showOSD(VodPlayerErrorText.message((error as? VodPlayerError) ?? .storageUnavailable, context: .markers), symbol: "exclamationmark.triangle")
                return
            }
            if mark == .midrollEnd { ui.vodPlayback.midrollDraftStart = nil }
            refreshVodSkipMarkers()
            ui.showOSD(rememberedText(mark, at: position, start: draft, persistent: ui.vodPlayback.isPersistent), symbol: "forward.end")
        }
    }

    func rememberedText(_ mark: VodSkipMark, at position: Double, start: Double?, persistent: Bool) -> String {
        let t = FlayerFormat.time(position)
        switch mark {
        case .midrollStart:
            return FL("片中段起点 \(t)，到结束处再选“片中段到这里结束”")
        case .introEnd:
            return persistent ? FL("已记住片头结束点 \(t)") : FL("已记住片头结束点 \(t)（退出 Flayer 后失效）")
        case .outroStart:
            return persistent ? FL("已记住片尾开始点 \(t)") : FL("已记住片尾开始点 \(t)（退出 Flayer 后失效）")
        case .midrollEnd:
            let from = FlayerFormat.time(start ?? position)
            return persistent ? FL("已记住片中段 \(from)–\(t)") : FL("已记住片中段 \(from)–\(t)（退出 Flayer 后失效）")
        }
    }

    /// Takes one skip point away (the inspector's 移除这个跳过点), with 撤销.
    func removeVodSkipPoint(_ ref: VodSkipPointRef) {
        guard let key = ui.vodPlayback.titleKey, let previous = try? vodPlayback.profiles.markers(for: key) else { return }
        var next = previous
        switch ref {
        case .intro: next.introEnd = nil
        case .outro: next.outroStart = nil
        case .middle(let index):
            guard next.middle.indices.contains(index) else { return }
            next.middle.remove(at: index)
        }
        guard next != previous else { return }
        do {
            if next.introEnd == nil && next.outroStart == nil && next.middle.isEmpty { try vodPlayback.profiles.clearMarkers(for: key) }
            else { try vodPlayback.profiles.setMarkers(next, for: key) }
        } catch {
            ui.showOSD(VodPlayerErrorText.message((error as? VodPlayerError) ?? .storageUnavailable, context: .markers), symbol: "exclamationmark.triangle")
            return
        }
        refreshVodSkipMarkers()
        showMarkerUndo(text: FL("已移除这个跳过点"), key: key, previous: previous, kind: .remove)
    }

    /// Clears the skip points of the playing title, with 撤销.
    func clearVodSkipPoints() {
        guard let key = ui.vodPlayback.titleKey, let previous = try? vodPlayback.profiles.markers(for: key),
              previous.introEnd != nil || previous.outroStart != nil || !previous.middle.isEmpty else { return }
        do { try vodPlayback.profiles.clearMarkers(for: key) } catch {
            ui.showOSD(VodPlayerErrorText.message((error as? VodPlayerError) ?? .storageUnavailable, context: .markers), symbol: "exclamationmark.triangle")
            return
        }
        refreshVodSkipMarkers()
        showMarkerUndo(text: ui.vodPlayback.episodeNumber == 0 ? FL("已清除本片跳过点") : FL("已清除本剧跳过点"), key: key, previous: previous, kind: .clear)
    }

    private func showMarkerUndo(text: String, key: String, previous: VodSkipPoints, kind: VodPlayerPendingUndo.MarkerUndo) {
        let item = FlayerActionNoticeItem(
            symbol: "arrow.uturn.backward", text: text, actionTitle: FL("撤销"), action: .restoreMarkers(titleKey: key, previous),
            deadline: Date().addingTimeInterval(FlayerMotion.actionNoticeDuration), pausesOnHover: true)
        vodPendingUndo.marker = (item.id, kind)
        ui.showActionNotice(item)
    }

    // MARK: The notice and the undo

    /// Carries out the action of the notice on screen.
    func performActionNotice() {
        guard let notice = ui.actionNotice else { return }
        switch notice.action {
        case .undoSkip, .restoreMarkers:
            undoPendingPlayerAction()
        case .openLinePanel:
            ui.dismissActionNotice()
            openVodLinePanel(showingReasons: allowsVodSettings.allowsVod(.sourceExplanations))
        }
    }

    /// The title of the undo the action notice offers right now (撤销跳过片头, …); nil when nothing can be undone.
    var pendingPlayerUndoTitle: String? {
        if case .restoreMarkers? = ui.actionNotice?.action, let marker = vodPendingUndo.marker, marker.noticeID == ui.actionNotice?.id {
            return marker.kind == .clear ? FL("撤销清除跳过点") : FL("撤销移除跳过点")
        }
        if let skip = vodPendingUndo.skip { return VodSkipRules.undoTitle(skip.kind) }
        return nil
    }

    /// Undoes what the action notice offers. False when nothing was pending.
    @discardableResult
    func undoPendingPlayerAction() -> Bool {
        if case .restoreMarkers(let key, let points)? = ui.actionNotice?.action {
            do { try vodPlayback.profiles.setMarkers(points, for: key) } catch {
                ui.dismissActionNotice()
                ui.showOSD(VodPlayerErrorText.message((error as? VodPlayerError) ?? .storageUnavailable, context: .markers), symbol: "exclamationmark.triangle")
                return false
            }
            ui.dismissActionNotice()
            vodPendingUndo.marker = nil
            refreshVodSkipMarkers()
            return true
        }
        var skipID = vodPendingUndo.skip?.id
        if case .undoSkip(let id)? = ui.actionNotice?.action { skipID = id }
        guard let skipID else { return false }
        let undone = vodPlayback.undoSkip(skipID)
        vodPendingUndo.skip = nil
        ui.dismissActionNotice()
        if undone { ui.showOSD(FL("已撤销，这一集不再跳过这一段"), symbol: "arrow.uturn.backward") }
        else { ui.showOSD(FL("撤销已过期"), symbol: "exclamationmark.triangle") }
        return undone
    }

    // MARK: The series' speed

    /// What the speed menu knows of the series' own speed; nil outside an episode of a 影视 series or with the switch off.
    var vodRateMemory: VodRateMemoryState? {
        _ = ui.vodPlayback.revision
        guard !isVodFixture else { return nil }
        let current = model.rate
        let isVod = VodLineMenuRules.isVodPlayback(url: model.media?.sourceURL)
        guard SpeedMenuRules.showsMemoryRows(allowsSeriesRate: isVod && vodPlayback.enabled(.seriesRate), isVodPlayback: isVod,
                                             episodeNumber: ui.vodPlayback.episodeNumber), let key = ui.vodPlayback.titleKey else { return nil }
        return VodRateMemoryState(current: current, stored: try? vodPlayback.profiles.rate(for: key), titleKey: key)
    }

    /// 本剧记住 1.5× (on) or 本剧不再记住倍速 (off).
    func setVodRateMemory(_ on: Bool) {
        guard let key = ui.vodPlayback.titleKey, vodRateMemory != nil else { return }
        do {
            try vodPlayback.profiles.setRate(on ? model.rate : nil, for: key)
        } catch {
            ui.showOSD(VodPlayerErrorText.message((error as? VodPlayerError) ?? .storageUnavailable, context: .playback), symbol: "exclamationmark.triangle")
            return
        }
        ui.vodPlayback.revision &+= 1
        ui.showOSD(on ? FL("本剧记住 \(FlayerFormat.rate(model.rate))") : FL("本剧不再记住倍速"), symbol: "speedometer")
    }

    /// 恢复默认倍速: forgets the series' speed and plays at 1× without remembering that 1× again.
    func restoreDefaultVodRate() {
        guard let key = ui.vodPlayback.titleKey, vodRateMemory != nil else { return }
        do {
            try vodPlayback.profiles.setRate(nil, for: key)
        } catch {
            ui.showOSD(VodPlayerErrorText.message((error as? VodPlayerError) ?? .storageUnavailable, context: .playback), symbol: "exclamationmark.triangle")
            return
        }
        controller.setPlaybackRate(1, rememberForVod: false)
        ui.vodPlayback.revision &+= 1
        ui.showOSD(FL("已恢复默认倍速"), symbol: "speedometer")
    }

    // MARK: Live and the line panel

    /// A live stream is playing and is not on its way back to the live edge.
    var canReturnToLive: Bool { model.live != nil && !liveIsReturning }

    /// The live stream is on its way back to the live edge (the coordinator's, or what a fixture of the picture renderer says).
    var liveIsReturning: Bool { vodPendingUndo.liveState?.returning ?? controller.isReturningToLive }

    /// The live stream is behind the live edge.
    var liveIsBehind: Bool { vodPendingUndo.liveState?.behind ?? controller.isBehindLiveEdge }

    func returnToLive() { controller.seek(.liveEdge) }

    /// 管理本剧跳过点…: the inspector's chapters page, scrolled to the list of skip points (an open inspector on another page changes its
    /// page; one that is already there stays).
    func manageVodSkipPoints() {
        if !(ui.inspectorVisible && ui.inspectorTab == .chapters) { ui.toggleInspector(.chapters) }
        ui.inspectorScrollTarget = .vodSkipPoints
    }

    /// Opens the panel of the lines over the video; with `showingReasons` its 选线理由 part is open.
    func openVodLinePanel(showingReasons: Bool) {
        guard VodLinePlayback.showsControls(session: self) else { return }
        ui.vodPlayback.linePanelShowsReasons = showingReasons
        VodLinePlayback.openDetail(session: self)
    }
}

/// The texts of a 影视 playback error (the playback, the skip-point import and export, and the ad rules share them).
enum VodPlayerErrorText {
    enum Context { case playback, markers, transfer }

    static func message(_ error: VodPlayerError, context: Context) -> String {
        switch error {
        case .disabled: return FL("这项功能已在设置中关闭。")
        case .invalidTitle: return FL("无法识别这部影视，跳过点没有保存。")
        case .invalidMarkers: return FL("跳过点的时间不合理，没有保存。")
        case .invalidRate: return FL("倍速超出可以记住的范围。")
        case .invalidDocument: return FL("文件不是有效的跳过点文件。")
        case .unsupportedVersion: return FL("跳过点文件来自更新的版本，无法读取。")
        case .limitExceeded: return context == .markers ? FL("片中段最多 64 段。") : FL("超出数量上限。")
        case .storageUnavailable: return FL("无法读写本机的影视播放记录。")
        case .invalidRule: return FL("广告规则无效。")
        case .notVodPlayback: return FL("当前播放的不是影视。")
        case .effectsUnavailable: return FL("需要 mpv 内核，且片源已经开始播放。")
        case .incompatiblePictureMode: return FL("全局画面效果为“关闭”或“自定义”时，不能单独选择。")
        }
    }
}
