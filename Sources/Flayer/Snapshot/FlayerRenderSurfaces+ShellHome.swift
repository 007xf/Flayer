import AppKit
import SwiftUI

extension FlayerRenderSurfaces {
    // MARK: Fixtures (invented titles, folders and addresses; no installed application is read)

    private static func followDate(_ minutes: Int) -> Date { Date(timeIntervalSince1970: 1_790_000_000 + Double(minutes) * 60) }

    private static func followID(_ n: Int) -> UUID { UUID(uuidString: String(format: "00000000-0000-4000-8000-%012d", n)) ?? UUID() }

    private static func followRecord(_ n: Int, _ title: String, watchedThrough: Int = 0) -> VodFollowRecord {
        VodFollowRecord(id: followID(n), title: title, year: nil, season: nil, subscribedAt: followDate(0), watchedThrough: watchedThrough,
                        preferences: .init(), nextCheck: followDate(0))
    }

    private static func followEvent(_ n: Int, series: Int, _ kind: VodFollowEvent.Kind, episodes: [Int], upgrade: VodFollowUpgrade? = nil,
                                    minutes: Int) -> VodFollowEvent {
        VodFollowEvent(id: followID(100 + n), subscriptionID: followID(series), kind: kind, episodes: episodes, upgrade: upgrade,
                       createdAt: followDate(minutes))
    }

    /// The block's data for the first `count` series of the invented follow list, built by the rules from invented records and
    /// events (so the sample runs the rules too).
    static func shellHomeFollowRows(count: Int, narrow: Bool = false) -> HomeFollowUpdatesData {
        let upgrade = VodFollowUpgrade(episode: 4, sourceID: followID(900), line: "line-fixture", height: 1080)
        let records = [followRecord(1, narrow ? "星环战记 第一季 · 4K 超高清修复特别版" : "星环战记", watchedThrough: 6),  // l10n-ignore
                       followRecord(2, narrow ? "晴空物语 第二季 · 4K 超高清修复特别版（上篇）" : "晴空物语"),  // l10n-ignore
                       followRecord(3, narrow ? "时轨之门 第三季 · 4K 超高清版" : "时轨之门", watchedThrough: 3),  // l10n-ignore
                       followRecord(4, "雾港的回声", watchedThrough: 1), followRecord(5, "星环战记 第二季")]  // l10n-ignore
        let events = [followEvent(1, series: 1, .episodesAdded, episodes: [7], minutes: 50),
                      followEvent(2, series: 2, .firstAvailable, episodes: [1], minutes: 40),
                      followEvent(3, series: 3, .qualityUpgrade, episodes: [], upgrade: upgrade, minutes: 30),
                      followEvent(4, series: 4, .episodesAdded, episodes: [2, 3, 4], minutes: 20),
                      followEvent(5, series: 5, .gapsFilled, episodes: [5, 8], minutes: 10)]
        return HomeFollowUpdatesRules.data(records: Array(records.prefix(count)), events: Array(events.prefix(count)), allows: { _ in true })
    }

    /// The home screen with the follow block's data fixed. 影视 is on and so is the follow switch, as they must be for the block to exist.
    private static func followStage(_ env: FlayerRenderEnv, scene: FlayerRenderHomeFixture.Scene = .many, data: HomeFollowUpdatesData,
                                    cinema: Bool = false, note: String) -> FlayerRenderBuilt {
        var built = homeStage(env, scene) { session in
            FlayerPreferencesStore.shared.value.vodEnabled = true
            FlayerPreferencesStore.shared.value.setVodOptIn(.seriesSubscriptions, to: true)
            FlayerPreferencesStore.shared.value.cinemaEnabled = cinema
            session.snapshotFollowUpdates = data
        }
        built.notes.append("The block's rows are built by HomeFollowUpdatesRules from invented follow records and events; nothing is read from the follow store (the 影视 store is never built). The title 星环战记 第二季 is the fifth invented series.")   // l10n-ignore: a render note, never shown
        built.notes.append(note)
        return built
    }

    /// The block alone, in the width it has on the page of a wide window and of a 520 pt one: on the page it is below the first screen.
    private static func followRows(width: CGFloat) -> FlayerRenderSurface {
        .init(name: "shell-news-rows-" + String(Int(width)), group: "shell-home", size: CGSize(width: width + 48, height: 440)) { env in
            env.fixture.apply(.home)
            let block = HomeFollowUpdatesSection(data: shellHomeFollowRows(count: 3, narrow: true)).padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(FlayerPalette.Surface.background).flayerFamilyRoot(.room).flayerTextScaleRoot()
            var built = FlayerRenderBuilt(view: env.host(block))
            built.notes.append("Every line says which episode it plays: beside the title, or under it when the width or the text size leaves no room.")
            return built
        }
    }

    static func shellHomeShare(hasCode: Bool) -> HandoffItem {
        .shareLink(HandoffShareLink(link: "https://pan.example.invalid/s/1a2b3c4d", shareID: "1a2b3c4d", extractionCode: hasCode ? "x7k2" : nil))
    }

    private static let shellHomeServices = HandoffSheetServices(icon: { _ in .symbol("externaldrive") }, fileSize: { _ in nil })

    private static let shellHomeResourceTitle = "星环战记 第一季 4K"  // l10n-ignore

    private static func panSouSheet(_ name: String, note: String, info: PanSouSheetInfo, hasClient: Bool = true) -> FlayerRenderSurface {
        .init(name: name, group: "shell-home") { env in
            let shellHomeShare = Self.shellHomeShare(hasCode: info.hasExtractionCode)
            let candidates = hasClient ? [handoffCloud] : []
            let preselected = hasClient ? handoffCloud : nil
            let designed = hasClient ? HandoffSheetPresenter.confirmHeight : HandoffSheetPresenter.noApplicationHeight
            var built = dialog(env, width: FlayerMetrics.handoffSheetWidth) {
                let sheet = HandoffConfirmSheet(items: [shellHomeShare], candidates: candidates, preselected: preselected, services: shellHomeServices,
                                                panSou: info, finish: { _ in })
                let height = HandoffSheetPresenter.openingHeight(items: [shellHomeShare], candidates: candidates, preselected: preselected,
                                                                 services: shellHomeServices, designed: designed, panSou: info)
                sheet.frame(minHeight: height, alignment: .top)
            }
            built.notes.append("The hand-off sheet of a 网盘资源 share at the height the presenter opens it at; the application icon is a symbol, and the picture is the sheet's content (the way the system opens it is not drawn).")  // l10n-ignore: a render note, never shown
            built.notes.append(note)
            return built
        }
    }

    static func shellHomeCloudPrompt(count: Int) -> HandoffCandidatePrompt {
        let names = ["星环战记 S01E01.mp4", "星环战记 S01E02.mp4", "雾港的回声 花絮.mp4"]  // l10n-ignore
        let sizes: [Int64?] = [1_200_000_000, 1_100_000_000, nil]
        let items = names.prefix(count).enumerated().map { index, name in
            HandoffArrival(id: followID(301 + index), name: name, place: .cloud, folderName: "来自夸克",  // l10n-ignore
                           url: URL(fileURLWithPath: "/Fixture/Cloud").appendingPathComponent(name), size: sizes[index],
                           date: followDate(3 - index))
        }
        return HandoffCandidatePrompt(requestID: followID(300), resourceTitle: shellHomeResourceTitle, candidates: items)
    }

    /// Shared with layout tests; the watcher's in-memory list is the same one the ordinary notice reads.
    static func seedShellHomeCandidates(_ session: FlayerSession, count: Int) {
        let prompt = shellHomeCloudPrompt(count: count)
        var arrivals = prompt.candidates
        if count == 1 {
            let name = "时轨之门.mp4"  // l10n-ignore
            arrivals.append(HandoffArrival(id: followID(304), name: name, place: .local, folderName: "Fixture",
                                          url: URL(fileURLWithPath: "/Fixture").appendingPathComponent(name), size: nil, date: followDate(0)))
        }
        session.handoffArrivals.seedForSnapshot(arrivals)
        session.snapshotCloudCandidate = prompt
    }

    private static func cloudStage(_ env: FlayerRenderEnv, count: Int) -> FlayerRenderBuilt {
        var built = homeStage(env, .many) { session in
            FlayerPreferencesStore.shared.value.vodEnabled = true
            FlayerPreferencesStore.shared.value.setVodOptIn(.seriesSubscriptions, to: false)
            FlayerPreferencesStore.shared.value.setVodOptIn(.panSou, to: true)
            FlayerPreferencesStore.shared.value.handoffRemindsWhenDownloaded = true
            seedShellHomeCandidates(session, count: count)
        }
        built.notes.append(count == 1
            ? "One pending cloud video above a separate ordinary download. The prompt and arrivals are fixed samples; no watch runs."
            : "Three pending cloud videos; none appears in the ordinary download notice. Fixed samples, not a live watch.")
        return built
    }

    static let shellHome: [FlayerRenderSurface] = [
        .init(name: "shell-follow-updates", group: "shell-home", size: CGSize(width: 1180, height: 900)) { env in
            followStage(env, data: shellHomeFollowRows(count: 3), note: "Three series have news (更新了第 7 集, 已开播, 第 4 集有更清晰的线路（1080p）), newest first, each with 播放第 N 集 and the dismiss button; no 全部 button.")   // l10n-ignore: a render note, never shown
        },
        .init(name: "shell-follow-updates-more", group: "shell-home", size: CGSize(width: 1180, height: 900)) { env in
            followStage(env, data: shellHomeFollowRows(count: 5), note: "Five series have news: the first three rows and 全部 5 部 at the right of the title.")   // l10n-ignore: a render note, never shown
        },
        .init(name: "shell-follow-updates-narrow-520", group: "shell-home", size: CGSize(width: 520, height: 900)) { env in
            followStage(env, data: shellHomeFollowRows(count: 3, narrow: true), cinema: true, note: "A 520 pt window, cinema enabled, no sidebar: a row whose news and episode do not fit beside the title says them under it.")
        },
        followRows(width: 700), followRows(width: 472),
        .init(name: "shell-follow-updates-error", group: "shell-home", size: CGSize(width: 1180, height: 900)) { env in
            followStage(env, data: HomeFollowUpdatesData(rows: [], totalRows: 0, notice: .readFailed(.storage)),
                        note: "The follow records could not be read: only the title and the notice 无法读取剧集更新。无法读写追更记录。 with 重试 and 知道了.")   // l10n-ignore: a render note, never shown
        },
        .init(name: "shell-follow-updates-first-launch", group: "shell-home", size: CGSize(width: 1180, height: 720)) { env in
            followStage(env, scene: .first, data: shellHomeFollowRows(count: 2), note: "An empty library: two rows above the first-launch card.")
        },
        panSouSheet("handoff-confirm-pansou", note: "A watched cloud folder (来自夸克) with 下载完成时在首页提醒 on, and a share that has an extraction code: the card shows the result's title and 夸克网盘分享 · 有提取码, never the link; there is no 以后直接转交 box.",   // l10n-ignore: a render note, never shown
                    info: PanSouSheetInfo(title: shellHomeResourceTitle, hasExtractionCode: true, watch: .willNotice(folderName: "来自夸克"))),  // l10n-ignore
        panSouSheet("handoff-confirm-pansou-no-folder", note: "No cloud folder is watched and the share has no extraction code: the folder row says 未选择 and the note says how to choose one.",   // l10n-ignore: a render note, never shown
                    info: PanSouSheetInfo(title: shellHomeResourceTitle, hasExtractionCode: false, watch: .noFolder)),
        panSouSheet("handoff-confirm-pansou-reminders-off", note: "A cloud folder is chosen but 下载完成时在首页提醒 is off: the folder row names the folder and the note says nothing will be found by itself.",   // l10n-ignore: a render note, never shown
                    info: PanSouSheetInfo(title: shellHomeResourceTitle, hasExtractionCode: true, watch: .remindersOff(folderName: "来自夸克"))),  // l10n-ignore
        panSouSheet("handoff-no-app-pansou", note: "No application can take a share link: the title and the card are those of a 网盘资源 share, the warning row and its note are followed by the cannot-save disclaimer, and the watched-folder rows are not drawn.",   // l10n-ignore: a render note, never shown
                    info: PanSouSheetInfo(title: shellHomeResourceTitle, hasExtractionCode: true, watch: .noFolder), hasClient: false),
        .init(name: "shell-cloud-candidate-single", group: "shell-home", size: CGSize(width: 1180, height: 720)) { env in
            cloudStage(env, count: 1)
        },
        .init(name: "shell-cloud-candidate-multi", group: "shell-home", size: CGSize(width: 1180, height: 720)) { env in
            cloudStage(env, count: 3)
        },
        .init(name: "shell-candidate-dialog", group: "shell-home") { env in
            let prompt = shellHomeCloudPrompt(count: 3)
            var built = dialog(env) {
                HandoffCandidateDialog(prompt: prompt, selection: prompt.candidates[1].id, finish: { _ in }).frame(height: 420)
            }
            built.notes.append("Three fixed choices, second selected. The last has no file size. The window sheet animation is not drawn.")
            return built
        },
    ]

    static func resetShellHome(_ session: FlayerSession) {}
}
