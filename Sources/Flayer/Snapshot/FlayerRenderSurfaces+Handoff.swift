import AppKit
import SwiftUI

extension FlayerRenderSurfaces {
    // MARK: Fixtures (invented hashes, bundle IDs and addresses; no installed application is read)

    private static let handoffHash = "3f5a1c9e0b7d42a68e1f9c3d5b7a2e4c6d8f0a1b"

    /// The hand-off coordinator of every render session: backed by the recording stand-in with no application and no cloud client, so a
    /// sample never asks the machine's LaunchServices and looks the same on every machine.
    static func standInHandoffCoordinator() -> HandoffCoordinator {
        let system = FakeHandoffSystem()
        return HandoffCoordinator(system: system, targets: HandoffTargets(system: system, cloudHelperInstalled: { false }, prefersCloudByLanguage: { false }))
    }

    private static func handoffMagnet(name: String?, hash: String = handoffHash) -> HandoffItem {
        let display = name.map { "&dn=" + ($0.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "") } ?? ""
        return .magnet(HandoffMagnet(link: "magnet:?xt=urn:btih:\(hash)\(display)", hashes: ["btih:" + hash], displayName: name))
    }

    private static let handoffTorrent: HandoffItem =
        .torrentFile(URL(fileURLWithPath: "/Fixture/Downloads/晴空物语.torrent"))  // l10n-ignore

    private static let handoffShare: HandoffItem =
        .shareLink(HandoffShareLink(link: "https://pan.example.invalid/s/1a2b3c4d", shareID: "1a2b3c4d", extractionCode: "x7k2"))

    private static func handoffTarget(_ name: String, kind: HandoffTarget.Kind, method: HandoffMethod) -> HandoffTarget {
        HandoffTarget(bundleIdentifier: "example.invalid." + (kind == .cloudDrive ? "cloud" : "downloader"), displayName: name,
                      applicationURL: URL(fileURLWithPath: "/Fixture/Applications/\(name).app"), kind: kind, method: method)
    }

    private static let handoffLocal = handoffTarget("示例下载器", kind: .bitTorrentClient, method: .openDirectly)  // l10n-ignore
    private static let handoffLocalB = handoffTarget("示例下载器 B", kind: .bitTorrentClient, method: .openDirectly)  // l10n-ignore
    /// Shared with the PanSou sheets; only the displayed name refers to the client.
    static let handoffCloud = handoffTarget("夸克", kind: .cloudDrive, method: .copyAndOpen)  // l10n-ignore
    /// The cloud client for a file: it cannot copy a link, so the file is shown in Finder and the client opened.
    private static let handoffCloudFile = handoffTarget(handoffCloud.displayName, kind: .cloudDrive, method: .revealAndOpen)
    /// The cloud client that is in the system's list for magnet links: the link goes to it as a URL.
    private static let handoffCloudDirect = handoffTarget(handoffCloud.displayName, kind: .cloudDrive, method: .openDirectly)

    /// Icons drawn as symbols on a rounded square: a render sample never reads a real application's icon.
    private static let handoffServices = HandoffSheetServices(
        icon: { .symbol($0.kind == .cloudDrive ? "externaldrive" : "arrow.down.circle") },
        fileSize: { _ in 2_400_000 })

    private static func handoffSheet(_ name: String, designed: CGFloat, note: String, items: [HandoffItem], candidates: [HandoffTarget],
                                     preselected: HandoffTarget?) -> FlayerRenderSurface {
        .init(name: name, group: "dialog") { env in
            var built = dialog(env, width: FlayerMetrics.handoffSheetWidth) {
                let sheet = HandoffConfirmSheet(items: items, candidates: candidates, preselected: preselected, services: handoffServices, finish: { _ in })
                let height = HandoffSheetPresenter.openingHeight(items: items, candidates: candidates, preselected: preselected, services: handoffServices, designed: designed)
                sheet.tint(FlayerPalette.accent).frame(height: height)
            }
            built.notes.append("The hand-off sheet at the height the presenter opens it at: what its content needs, with the buttons right under the last group; the application icons are symbols.")
            built.notes.append(note)
            return built
        }
    }

    private static func downloaded(_ name: String, _ date: Date) -> HandoffArrival {
        HandoffArrival(id: UUID(), name: name, place: .local, folderName: "Downloads", url: URL(fileURLWithPath: "/Fixture/Downloads/" + name),
                       size: 734_003_200, date: date)
    }

    /// `bare`: no folder chosen and no application found, the state with the disabled reminder switch and both notes.
    private static func downloadSettings(_ name: String, note: String, bare: Bool = false) -> FlayerRenderSurface {
        let size = CGSize(width: 860, height: 980)
        return .init(name: name, group: "settings", size: size) { env in
            let inputs = bare
                ? HandoffSettingsInputs(applications: [], cloudApplicationName: nil, automaticPrefersCloud: false)
                : HandoffSettingsInputs(applications: [handoffLocal, handoffTarget("示例下载器 B", kind: .bitTorrentClient, method: .openDirectly), handoffCloud],  // l10n-ignore
                                        cloudApplicationName: handoffCloud.displayName, automaticPrefersCloud: false)
            var built = titledWindow(env, title: FL("Flayer 设置"), size: size) {
                let state = FlayerSettingsState(session: env.session)
                let _ = { state.selection = .pane(.library) }()
                FlayerSettingsRoot(state: state).environment(\.handoffSettingsInputs, inputs)
            }
            // The window builder resets the preferences, so the folder is set after it.
            FlayerPreferencesStore.shared.value.handoffLocalWatchFolder = bare ? nil : FlayerRenderPath.home.appendingPathComponent("Downloads", isDirectory: true).path
            FlayerPreferencesStore.shared.value.handoffApplicationBundleID = nil
            built.notes.append("The playlist and library page, drawn 980 pt tall so that its last group (the hand-off one) is in the picture. The applications are fixed stand-ins; the folder, when present, is an invented Downloads path.")
            built.notes.append(note)
            return built
        }
    }

    static let handoff: [FlayerRenderSurface] = [
        handoffSheet("handoff-confirm-magnet", designed: HandoffSheetPresenter.confirmHeight,
                     note: "A magnet link with a name, handed to a local downloader; a second downloader exists, so the Change menu button sits beside the name. The \"without asking\" box is unticked; Return is the main button.",
                     items: [handoffMagnet(name: "雾港的回声 第3集.mkv")], candidates: [handoffLocal, handoffLocalB], preselected: handoffLocal),  // l10n-ignore
        handoffSheet("handoff-confirm-torrent", designed: HandoffSheetPresenter.confirmHeight,
                     note: "A .torrent file: its name and its size on the card's two lines.",
                     items: [handoffTorrent], candidates: [handoffLocal], preselected: handoffLocal),
        handoffSheet("handoff-confirm-share", designed: HandoffSheetPresenter.confirmHeight,
                     note: "A share link: only the cloud method exists, so there is no method switch; the card shows the link and its extraction code.",
                     items: [handoffShare], candidates: [handoffCloud], preselected: handoffCloud),
        handoffSheet("handoff-confirm-cloud-mode", designed: HandoffSheetPresenter.confirmHeight,
                     note: "A magnet link with both methods available and the cloud one selected: the note and the main button follow it.",
                     items: [handoffMagnet(name: "雾港的回声 第3集.mkv")], candidates: [handoffLocal, handoffCloud], preselected: handoffCloud),  // l10n-ignore
        handoffSheet("handoff-confirm-cloud-direct", designed: HandoffSheetPresenter.confirmHeight,
                     note: "A magnet link with the cloud client selected that the system lists for magnet links: the link goes to it as a URL, and the note is the cloud one (no advice about a client's download options).",
                     items: [handoffMagnet(name: "雾港的回声 第3集.mkv")], candidates: [handoffLocal, handoffCloudDirect], preselected: handoffCloudDirect),  // l10n-ignore
        handoffSheet("handoff-confirm-torrent-cloud", designed: HandoffSheetPresenter.confirmHeight,
                     note: "A .torrent file with both methods available and the cloud one selected: the file is shown in Finder and the client opened, so the note and the main button say so.",
                     items: [handoffTorrent], candidates: [handoffLocal, handoffCloudFile], preselected: handoffCloudFile),
        handoffSheet("handoff-confirm-batch", designed: HandoffSheetPresenter.confirmHeight,
                     note: "Five magnet links pasted at once: the first three are listed, then the count of the rest; one answer covers the batch.",
                     items: [handoffMagnet(name: "雾港的回声 第3集.mkv"), handoffMagnet(name: "雾港的回声 第4集.mkv", hash: "4b7e2d9a1c5f8036ae1d7b9c2f4e6a8d0b3c5e7f"), handoffMagnet(name: nil, hash: "5c8f3e0b2d6a9147bf2e8cad3a5f7b9e1c4d6f80"),  // l10n-ignore
                             handoffMagnet(name: "星环战记.mkv", hash: "6d9a4f1c3e7b0258c03f9dbe4b6a8c0f2d5e7a91"), handoffMagnet(name: "晴空物语.mkv", hash: "7eab5a2d4f8c1369d14a0ecf5c7b9d1a3e6f8ba2")], candidates: [handoffLocal], preselected: handoffLocal),  // l10n-ignore
        handoffSheet("handoff-no-app-torrent", designed: HandoffSheetPresenter.noApplicationHeight,
                     note: "No application opens .torrent files: the row and the note name torrent files, and the main button shows the file in Finder.",
                     items: [handoffTorrent], candidates: [], preselected: nil),
        handoffSheet("handoff-no-app", designed: HandoffSheetPresenter.noApplicationHeight,
                     note: "No application takes magnet links: the card stays, the row says so, and the main button copies the link.",
                     items: [handoffMagnet(name: "雾港的回声 第3集.mkv")], candidates: [], preselected: nil),  // l10n-ignore
        handoffSheet("handoff-no-app-share", designed: HandoffSheetPresenter.noApplicationHeight,
                     note: "No application can save share links (the cloud client is gone): the row and the note name share links, and the main button copies the link.",
                     items: [handoffShare], candidates: [], preselected: nil),
        .init(name: "home-download-notice", group: "home", usesWindowSize: true) { env in
            var built = homeStage(env, .many) {
                $0.handoffArrivals.seedForSnapshot([downloaded("雾港的回声 第3集.mkv", Date())])  // l10n-ignore
            }
            built.notes.append("One finished download: the notice at the top of the home content with Play and Dismiss.")
            return built
        },
        .init(name: "home-download-notice-multi", group: "home", usesWindowSize: true) { env in
            var built = homeStage(env, .many) {
                // Newest first: 雾港的回声 第3集 was found first.
                $0.handoffArrivals.seedForSnapshot([downloaded("晴空物语.mkv", Date()), downloaded("雾港的回声 第4集.mkv", Date()), downloaded("雾港的回声 第3集.mkv", Date())])  // l10n-ignore
            }
            built.notes.append("Three finished downloads: the count and the first file found, with Play All and Dismiss.")
            return built
        },
        downloadSettings("settings-handoff", note: "The hand-off group with a local downloader, a second one in the pop-up, the cloud client present and a chosen folder."),
        downloadSettings("settings-handoff-no-folder", note: "The hand-off group with no folder chosen and no application found: the reminder switch is off and dimmed, and both notes show.", bare: true),
    ]
}
