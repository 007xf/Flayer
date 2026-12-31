import Foundation

/// Rules that the 追更 list, the 影视 detail and the home screen's 剧集更新 share.
enum VodFollowRules {
    /// The follow record of `title`: the one that matches by name, season and year. Among several the one with the same year comes
    /// first, else the one followed first.
    static func record(for title: VodTitle, in records: [VodFollowRecord]) -> VodFollowRecord? {
        let matching = records.filter { VodFollowCatalog.matches(title, $0) }
        guard matching.count > 1 else { return matching.first }
        let sameYear = matching.filter { $0.year != nil && $0.year == title.year }
        return (sameYear.isEmpty ? matching : sameYear).min { $0.subscribedAt < $1.subscribedAt }
    }
}

enum VodFollowListRules {
    /// The one text of each follow error, for every place that shows one. nil: the entry is gone, so nothing is shown.
    static func message(for error: VodFollowError) -> String? {
        switch error {
        case .disabled: return nil
        case .invalidInput: return FL("片名、年份或季数不符合要求。")
        case .notFound: return FL("找不到这条追更记录，可能已经取消。")
        case .ambiguous: return FL("影视源里有多部同名的剧，暂时无法确定是哪一部。")
        case .noSources: return FL("没有可用的影视源。")
        case .unavailable: return FL("影视源暂时没有回应，请稍后重试。")
        case .stale: return FL("追更记录已经变化，请重试。")
        case .storage: return FL("无法读写追更记录。")
        case .conflict: return FL("追更记录刚被别处修改，请重试。")
        case .limit: return FL("追更数量已达上限（\(VodFollowState.maximumSubscriptions) 部）。先取消一些不再看的剧。")
        }
    }
}

/// Plays or opens a followed series: the one flow of the home screen's 播放第 %@ 集 and the 追更 list's buttons.
@MainActor enum VodFollowPlayback {
    enum Outcome: Equatable {
        /// The user went elsewhere while the search ran (another page, something playing, another search).
        case abandoned
        /// No title or several matched: the search results stay on screen for the user to choose.
        case results
        /// One title matched and its detail is open (no episode asked for, or its address could not be had).
        case detail
        /// One title matched and the episode was opened.
        case playing
    }

    /// What the flow does to the app; the live one is `Steps.live(session:)`, tests give their own.
    struct Steps {
        var acknowledge: @MainActor (Set<UUID>) -> Void
        var presentSearch: @MainActor () -> Void
        var search: @MainActor (String) async -> Void
        var userMovedAway: @MainActor (String) -> Bool
        var matches: @MainActor (VodFollowRecord) -> [VodTitle]
        var openDetail: @MainActor (VodTitle) async -> VodTitle?
        var play: @MainActor (VodTitle, Int) -> Bool

        var store: VodStore? = nil

        /// `opens`: the run is about to open this title's detail.
        @MainActor static func live(session: FlayerSession, opens: @escaping @MainActor (VodTitle) -> Void = { _ in }) -> Steps {
            var departure: UInt64?
            return Steps(
                acknowledge: { ids in try? session.vod.discovery.acknowledgeEvents(ids) },
                presentSearch: {
                    session.presentVod()
                    session.ui.vodPageMode = .search
                    departure = session.ui.vodDepartureGeneration
                },
                search: { title in
                    let search = session.vod.search(title)
                    await search.value
                    if search.isCancelled { departure = nil }
                },
                userMovedAway: { title in
                    Task.isCancelled || departure != session.ui.vodDepartureGeneration || session.ui.vodPageMode != .search
                        || session.ui.navigation.pageBehindSettings != .vod || session.filmIsHere
                        || session.vod.lastSubmittedQuery != title.trimmingCharacters(in: .whitespacesAndNewlines)
                },
                matches: { record in session.vod.results.compactMap { VodFollowCatalog.candidate($0, for: record) } },
                openDetail: { match in
                    let departure = session.ui.vodDepartureGeneration
                    opens(match)
                    let loading = session.vod.openDetail(for: match, autoProbe: false)
                    await loading.value
                    guard !Task.isCancelled, !loading.isCancelled, session.ui.vodDepartureGeneration == departure,
                          let detail = session.vod.selectedTitle, detail.id == match.id else { return nil }
                    return detail
                },
                play: { title, episode in
                    guard let source = session.vod.followPlaybackSource(for: title, episode: episode) else { return false }
                    session.open(FlayerOpenRequest(source: .url(source.url), startTime: nil))
                    return true
                }, store: session.vod)
        }
    }

    /// Opens the series of `record` and, with an episode, plays it. `acknowledging` are the news events the user acts on: they are
    /// marked as read after the requested title opens; an ambiguous or abandoned search leaves them pending.
    @discardableResult
    static func open(_ record: VodFollowRecord, episode: Int?, acknowledging: Set<UUID>, session: FlayerSession,
                     opens: @escaping @MainActor (VodTitle) -> Void = { _ in }) async -> Outcome {
        await run(record, episode: episode, acknowledging: acknowledging, steps: .live(session: session, opens: opens))
    }

    @discardableResult
    static func run(_ record: VodFollowRecord, episode: Int?, acknowledging: Set<UUID>, steps: Steps) async -> Outcome {
        steps.presentSearch()
        await steps.search(record.title)
        if steps.userMovedAway(record.title) { return .abandoned }
        var matches = steps.matches(record)
        if let store = steps.store {
            var failed = !store.searchFailures.isEmpty
            do {
                while try VodFollowCatalog.needsAnotherPage(
                    matches, for: record, page: store.currentPage, hasMore: store.hasMoreResults,
                    failed: failed, options: store.supplyOptions
                ) {
                    let previous = store.currentPage
                    let loading = store.loadMore()
                    await loading.value
                    guard !loading.isCancelled, !steps.userMovedAway(record.title) else { return .abandoned }
                    guard store.currentPage == previous + 1 else { return .results }
                    failed = failed || !store.searchFailures.isEmpty
                    matches = steps.matches(record)
                }
            } catch { return .results }
        }
        guard matches.count == 1, let match = matches.first else { return .results }
        guard let opened = await steps.openDetail(match), !steps.userMovedAway(record.title) else { return .abandoned }
        if let store = steps.store {
            // A year found only in detail must match before any media request or acknowledgement.
            guard VodFollowCatalog.matches(opened, record) else {
                store.closeDetail()
                return .results
            }
            let probing = store.probeLines(for: opened)
            await probing.value
            guard !probing.isCancelled, store.selectedTitle?.id == opened.id,
                  !steps.userMovedAway(record.title) else { return .abandoned }
        }
        if !acknowledging.isEmpty { steps.acknowledge(acknowledging) }
        guard let episode else { return .detail }
        return steps.play(opened, episode) ? .playing : .detail
    }
}
