import AppKit
import SwiftUI

/// Pure inputs for the sections. No page fixture, subscriptions or player are needed.
enum VodFollowSamples {
    static let date = Date(timeIntervalSince1970: 1_797_033_600)
    static let first = "时轨之门" // l10n-ignore
    static let second = "星环战记" // l10n-ignore
    static let third = "晴空物语" // l10n-ignore
    static let fourth = "雾港的回声" // l10n-ignore
    static let next = "时轨之门 第二季" // l10n-ignore
    static let later = "星环战记 剧场版" // l10n-ignore
    static let last = "晴空物语 第二季" // l10n-ignore
    static let feed = CreatorFeedListing(id: UUID(), name: fourth, itemCount: 3)
    static let source = URL(string: "https://feed.invalid/")!
    static let candidate = URL(string: "https://feed.invalid/feed.xml")!

    static func record(_ name: String, known: Set<Int> = [1, 2, 3], watched: Int = 1) -> VodFollowRecord {
        var record = VodFollowRecord(id: UUID(), title: name, year: 2026, season: nil, subscribedAt: date,
                                     watchedThrough: watched, preferences: .init(), nextCheck: date)
        record.knownEpisodes = known
        record.lastAvailableEpisodes = known
        return record
    }

    static var list: VodFollowListData {
        var access = VodPageAvailability()
        access.follow = true
        access.upcoming = true
        access.followPreferences = true
        access.followUpgrades = true
        let new = record(first), quality = record(second), failed = record(third)
        let gaps = record(fourth, known: [1, 3, 6]), checking = record(last)
        var waiting = record(next, known: [], watched: 0), paused = record(later)
        waiting.isUpcoming = true
        paused.enabled = false
        let change = VodFollowUpgrade(episode: 2, sourceID: UUID(), line: "A", height: 1080)
        let events: [VodFollowEvent] = [
            .init(id: UUID(), subscriptionID: new.id, kind: .episodesAdded, episodes: [3], upgrade: nil, createdAt: date),
            .init(id: UUID(), subscriptionID: quality.id, kind: .qualityUpgrade, episodes: [], upgrade: change,
                  createdAt: date.addingTimeInterval(-60))
        ]
        let rows = VodFollowListRules.rows(records: [new, quality, failed, gaps, checking, waiting, paused],
                                           events: events, checking: [checking.id], errors: [failed.id: .unavailable],
                                           availability: access, now: date)
        return .init(rows: rows, intervalHours: 6, canAddUpcoming: true)
    }

    static func creators(failed: Bool = false, paused: Bool = false) -> CreatorFollowData {
        let people = [(first, "clock.invalid"), (second, "ring.invalid"), (fourth, "harbor.invalid")].map {
            CreatorRowModel(id: UUID(), name: $0.0, host: $0.1)
        }
        let items: [CreatorItemListing] = [
            .init(id: "1", title: first, date: date, hasMedia: true, canOpenOriginal: true),
            .init(id: "2", title: third, date: date.addingTimeInterval(-86_400), hasMedia: false, canOpenOriginal: true, isRead: true),
            .init(id: "3", title: second, date: date.addingTimeInterval(-172_800), hasMedia: true, canOpenOriginal: false, isRead: true)
        ]
        var a = CreatorFeedRowModel(listing: feed, enabled: !paused, lastSuccess: date.addingTimeInterval(-3600),
                                    lastRoute: .directFeed, isExpanded: !failed, items: .loaded(items, shown: items.count))
        var b = CreatorFeedRowModel(listing: .init(id: UUID(), name: third, itemCount: 0))
        if failed {
            a.lastError = .timeout
            b.lastError = .reviewCandidate
            b.reviewUntil = date.addingTimeInterval(3600)
        }
        return .init(creators: paused ? [] : people, feeds: paused ? [a] : [a, b])
    }
}

extension FlayerRenderSurfaces {
    static func resetVodFollow(_ session: FlayerSession) {}

    private static func vodFollowPage(_ env: FlayerRenderEnv, list: VodFollowListData? = nil) -> FlayerRenderBuilt {
        let page = VStack(alignment: .leading, spacing: 0) {
            if let list {
                let updates = list.rows.filter { $0.group == .updated }.count
                if let summary = VodFollowListRules.listSummary(count: list.rows.count, updated: updates) {
                    Text(summary).flayerFont(.callout).foregroundStyle(FlayerPalette.textSecondary)
                }
                VodFollowListBody(data: list)
            }
        }
        .padding(FlayerSpace.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(FlayerPalette.Surface.background)
        var built = FlayerRenderBuilt(view: env.host(page.flayerTextScaleRoot()))
        built.notes.append("Section body and summary alone; the page owns the mode selector. Native context menus are not photographed.")
        return built
    }

    /// The creators over the empty ground of the room, as posts have no pictures. With `words` the big line of the page stands above them.
    private static func creatorsPage(_ env: FlayerRenderEnv, size: CGSize, _ data: CreatorFollowData, words: Bool = false) -> FlayerRenderBuilt {
        env.session.ui.stage.setGeometry(RoomGeometry(size: size, contentX: 0))
        let line = RoomWords(items: [RoomWord(id: 0, title: FL("热门")), RoomWord(id: 1, title: FL("分类")), RoomWord(id: 2, title: FL("追更")), RoomWord(id: 3, title: FL("创作者"))],
                             selection: .constant(3))
        let page = RoomPage(page: "creators", focus: .soft, scrolls: false) { _ in
            VStack(alignment: .leading, spacing: 0) {
                if words { line.padding(.bottom, RoomMetrics.wordsBodyGap) }
                CreatorFollowBody(data: data, referenceDate: VodFollowSamples.date)
            }
            .padding(.top, words ? RoomMetrics.pageTop : RoomMetrics.margin)
        }
        .environment(\.roomFrame, RoomLayout.frame(windowSize: size, sidebarHidden: true))
        .background { RoomSoftGround(stage: env.session.ui.stage) }
        .flayerFamilyRoot(.room)
        .flayerTextScaleRoot()
        var built = FlayerRenderBuilt(view: env.host(page))
        built.size = size
        built.notes.append("The list alone; the page owns the sidebar and the top row. Native context menus are not photographed.")
        return built
    }

    private static func vodFollowForm<Content: View>(_ env: FlayerRenderEnv, @ViewBuilder content: () -> Content) -> FlayerRenderBuilt {
        var built = dialog(env, content)
        built.notes.append("Native text fields may not reproduce typed text or focus in a still image. No sample value is drawn over a field.")
        return built
    }

    private static let followSize = CGSize(width: 1100, height: 720)
    private static let followWide = CGSize(width: 1180, height: 720)
    private static let followSmall = CGSize(width: 700, height: 720)
    private static let followNarrow = CGSize(width: 640, height: 400)
    static let vodFollow: [FlayerRenderSurface] = [
        .init(name: "vod-follow-list", group: "vod", size: followSize) { env in
            vodFollowPage(env, list: VodFollowSamples.list)
        },
        .init(name: "vod-follow-empty", group: "vod", size: followSize) { env in
            vodFollowPage(env, list: .init(canAddUpcoming: true))
        },
        .init(name: "vod-follow-error", group: "vod", size: followSize) { env in
            vodFollowPage(env, list: .init(loadFailed: true))
        },
        .init(name: "vod-follow-no-sources", group: "vod", size: followSize) { env in
            var data = VodFollowSamples.list
            data.noSources = true
            return vodFollowPage(env, list: data)
        },
        .init(name: "vod-follow-narrow-640", group: "vod", size: followNarrow) { env in
            vodFollowPage(env, list: VodFollowSamples.list)
        },
        .init(name: "vod-upcoming-dialog", group: "vod") { env in
            vodFollowForm(env) { VodUpcomingForm(draft: .init(title: VodFollowSamples.third, year: "2027")) }
        },
        .init(name: "vod-upcoming-dialog-error", group: "vod") { env in
            vodFollowForm(env) { VodUpcomingForm(draft: .init(title: VodFollowSamples.third, year: "3000", visited: [.year])) }
        },
        .init(name: "vod-upcoming-dialog-exists", group: "vod") { env in
            vodFollowForm(env) { VodUpcomingForm(draft: .init(title: VodFollowSamples.third, year: "2027"), exists: true) }
        },
        .init(name: "vod-creators-list", group: "vod", size: followSize) { env in
            creatorsPage(env, size: followSize, VodFollowSamples.creators())
        },
        .init(name: "vod-creators-empty", group: "vod", size: followSize) { env in
            creatorsPage(env, size: followSize, .init())
        },
        .init(name: "vod-creators-feed-failed", group: "vod", size: followSize) { env in
            creatorsPage(env, size: followSize, VodFollowSamples.creators(failed: true))
        },
        .init(name: "vod-creators-narrow-640", group: "vod", size: followNarrow) { env in
            creatorsPage(env, size: followNarrow, VodFollowSamples.creators())
        },
        .init(name: "vod-creators-page", group: "vod", size: followWide) { env in
            creatorsPage(env, size: followWide, VodFollowSamples.creators(), words: true)
        },
        .init(name: "vod-creators-page-700", group: "vod", size: followSmall) { env in
            creatorsPage(env, size: followSmall, VodFollowSamples.creators(), words: true)
        },
        .init(name: "vod-creators-folded", group: "vod", size: followWide) { env in
            var data = VodFollowSamples.creators()
            data.feeds[0].isExpanded = false
            data.feeds[1].isRefreshing = true
            return creatorsPage(env, size: followWide, data)
        },
        .init(name: "vod-creators-login", group: "vod", size: followWide) { env in
            var data = VodFollowSamples.creators()
            data.feeds[1].lastError = .authorizationRequired
            data.notice = CreatorFollowRules.sourceToggleMessage(for: .authorizationRequired)
            return creatorsPage(env, size: followWide, data, words: true)
        },
        .init(name: "vod-creators-feed-failed-700", group: "vod", size: followSmall) { env in
            creatorsPage(env, size: followSmall, VodFollowSamples.creators(failed: true), words: true)
        },
        .init(name: "vod-creators-folded-700", group: "vod", size: followSmall) { env in
            // A long newest title and a state that says all it can.
            var data = VodFollowSamples.creators()
            data.feeds[0].isExpanded = false
            data.feeds[0].items = .unloaded
            data.feeds[0].newest = [VodFollowSamples.next, VodFollowSamples.later, VodFollowSamples.last].joined(separator: " ")
            data.creators[0] = CreatorRowModel(id: data.creators[0].id, name: [VodFollowSamples.next, VodFollowSamples.fourth, VodFollowSamples.last].joined(separator: " "),
                                               host: data.creators[0].host)
            return creatorsPage(env, size: followSmall, data, words: true)
        },
        .init(name: "vod-creators-load-failed", group: "vod", size: followWide) { env in
            creatorsPage(env, size: followWide, .init(notice: CreatorFollowRules.listReadNotice, loadFailed: true))
        },
        .init(name: "vod-creator-dialog-add", group: "vod") { env in
            vodFollowForm(env) { CreatorEditorForm(kind: .creator(nil)) }
        },
        .init(name: "vod-feed-dialog-add", group: "vod") { env in
            vodFollowForm(env) { CreatorEditorForm(kind: .feed) }
        },
        .init(name: "vod-feed-dialog-address", group: "vod") { env in
            let current = VodFollowSamples.candidate
            var built = vodFollowForm(env) {
                CreatorEditorForm(kind: .address(VodFollowSamples.feed),
                                  initial: .init(address: current.absoluteString, origin: current))
            }
            built.notes.append("The address is prefilled when the form opens. Change it to enable confirmation.")
            return built
        },
        .init(name: "vod-feed-dialog-address-stale", group: "vod") { env in
            let current = VodFollowSamples.candidate.deletingLastPathComponent().appendingPathComponent("updated.xml")
            var built = vodFollowForm(env) {
                CreatorEditorForm(kind: .address(VodFollowSamples.feed),
                                  initial: .init(address: current.absoluteString, origin: current),
                                  initialProblem: CreatorEditorRules.changedAddressNotice)
            }
            built.notes.append("Another edit changed the address. Read it back and leave confirmation disabled until a different one is entered.")
            return built
        },
        .init(name: "vod-feed-dialog-review", group: "vod") { env in
            dialog(env) {
                CreatorReviewForm(id: VodFollowSamples.feed.id, name: VodFollowSamples.feed.name,
                                  preview: .init(id: UUID(), address: VodFollowSamples.candidate, itemCount: 12,
                                                 discovered: VodFollowSamples.date))
            }
        },
        .init(name: "vod-follow-unsubscribe-confirm", group: "vod") { env in
            dialog(env) { VodUnsubscribeConfirmation(title: VodFollowSamples.first) }
        },
        .init(name: "vod-creators-feed-paused", group: "vod", size: followSize) { env in
            creatorsPage(env, size: followSize, VodFollowSamples.creators(paused: true))
        },
        .init(name: "vod-feed-dialog-source", group: "vod") { env in
            vodFollowForm(env) {
                CreatorEditorForm(kind: .source(VodFollowSamples.feed),
                                  initial: .init(address: VodFollowSamples.source.absoluteString,
                                                 origin: VodFollowSamples.candidate, recovery: true))
            }
        }
    ]
}
