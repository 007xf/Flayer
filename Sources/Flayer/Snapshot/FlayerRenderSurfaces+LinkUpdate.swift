import AppKit
import SwiftUI

extension FlayerRenderSurfaces {
    private static let linkUpdateSettingsSize = CGSize(width: 640, height: 430)
    private static let externalLinksSettingsSize = CGSize(width: 640, height: 300)

    // MARK: Fixtures

    /// A checker that is never asked: the rows only read its `isChecking`, and the surfaces inject the phase.
    private static func idleChecker() -> FlayerUpdateChecker {
        FlayerUpdateChecker(runningVersion: FlayerUpdateStatusModel.bundleVersion, readSchedule: { .init(automaticEnabled: true, lastCheck: nil, lastAnnouncedVersion: nil) },
                            recordCheck: { _ in }, recordAnnouncement: { _ in },
                            transport: { _, _ in throw FlayerUpdateChecker.Failure.offline })
    }

    private static let fixtureTag = "v9.0.0"
    static let fixtureRelease: FlayerUpdateChecker.Release = FlayerUpdateChecker.Release(
        version: fixtureTag, pageURL: URL(string: "https://example.invalid/Flayer/releases/tag/\(fixtureTag)")!,
        publishedAt: Date(timeIntervalSince1970: 1_767_225_600),
        notes: "## What is new\n- The link prompt names where an address came from.\n- Checking for updates from the app menu.\n- Faster opening of large libraries.\n- Smaller fixes.\n- A fifth line that is not shown.")!

    private static let fixtureCheckDate = Date(timeIntervalSince1970: 1_767_312_000)

    private static func updateModel(_ phase: FlayerUpdateStatusModel.Phase) -> FlayerUpdateStatusModel {
        FlayerUpdateStatusModel(checker: idleChecker(), phase: phase, runningVersion: FlayerUpdateStatusModel.bundleVersion, openPage: { _ in })
    }

    private static func linkRequest(_ address: String) -> FlayerExternalOpenService.PendingRequest {
        FlayerExternalOpenService.PendingRequest(target: URL(string: address)!)!
    }

    // MARK: Builders

    private static func linkDialog(_ name: String, address: String, note: String) -> FlayerRenderSurface {
        .init(name: name, group: "dialog") { env in
            var built = dialog(env) { FlayerExternalLinkDialog(request: linkRequest(address), finish: { _ in }) }
            built.notes.append(note)
            return built
        }
    }

    private static func updateSettings(_ name: String, phase: FlayerUpdateStatusModel.Phase, lastCheck: Date?, note: String) -> FlayerRenderSurface {
        .init(name: name, group: "settings", size: linkUpdateSettingsSize) { env in
            env.fixture.apply(.playing)
            FlayerPreferencesStore.shared.value.appUpdateLastCheck = lastCheck
            let model = updateModel(phase)
            let content = Form {
                Section(FL("Flayer 更新")) { FlayerUpdateSettingsRows(model: model, store: FlayerPreferencesStore.shared) }
            }
            .formStyle(.grouped)
            var built = FlayerRenderBuilt(view: env.host(content))
            built.size = linkUpdateSettingsSize
            built.titled = true
            built.title = FL("Flayer 设置")
            built.notes.append("The update section of the General pane as the pane builds it; the check result is injected, no request was made.")
            built.notes.append(note)
            return built
        }
    }

    private static func externalLinksSettings(_ name: String, hosts: [String], note: String) -> FlayerRenderSurface {
        .init(name: name, group: "settings", size: externalLinksSettingsSize) { env in
            env.fixture.apply(.playing)
            FlayerPreferencesStore.shared.clearRememberedLinkHosts()
            for host in hosts { FlayerPreferencesStore.shared.rememberLinkHost(host) }
            let content = Form {
                Section(FL("外部链接")) { ExternalLinkSourcesRows(store: FlayerPreferencesStore.shared) }
            }
            .formStyle(.grouped)
            var built = FlayerRenderBuilt(view: env.host(content))
            built.size = externalLinksSettingsSize
            built.titled = true
            built.title = FL("Flayer 设置")
            built.notes.append("The external-links section of the General pane as the pane builds it, on the snapshot's own preferences.")
            built.notes.append(note)
            return built
        }
    }

    private static func aboutUpdate(_ name: String, phase: FlayerUpdateStatusModel.Phase, note: String) -> FlayerRenderSurface {
        let width = FlayerMetrics.aboutWidth
        return .init(name: name, group: "window", size: CGSize(width: width, height: 560)) { env in
            let model = updateModel(phase)
            let height = FlayerUtilityWindows.fittingHeight(of: FlayerAboutView(updates: model).tint(FlayerPalette.accent), width: width) ?? 560
            var built = titledWindow(env, title: FL("关于 Flayer"), size: CGSize(width: width, height: height), hidesTitle: true) {
                FlayerAboutView(updates: model).flayerTextScaleRoot()
            }
            built.notes.append("The About window's content at its fitting size; the check result is injected, no request was made.")
            built.notes.append(note)
            return built
        }
    }

    static let linkUpdate: [FlayerRenderSurface] = [
        linkDialog("dialog-external-link-https", address: "https://media.example.invalid/live/channel-4?session=demo",
                   note: "An https link with a host: the source row names the host, the remember button is offered and the line under the form says what it does."),
        linkDialog("dialog-external-link-file", address: "file:///Volumes/Media/Movies/Alpine%20Trail%204K.mkv",
                   note: "A local file: the source is the local-file label, the target is the path, and there is no remember button."),
        linkDialog("dialog-external-link-long",
                   address: "https://cdn.example.invalid/streams/2026/11/19/events/evening-broadcast/master.m3u8?token=0123456789abcdef0123456789abcdef0123456789abcdef&expires=1767225600&region=eu-west-1&profile=high",
                   note: "A very long address: shown in full except that the middle is cut to two lines; the whole address is the tooltip and the Copy item."),
        updateSettings("settings-update-idle", phase: .idle, lastCheck: nil, note: "Before any check: the button, the switch on, and the not-checked-yet line."),
        updateSettings("settings-update-checking", phase: .checking, lastCheck: fixtureCheckDate, note: "A check is running: the button is disabled, a small progress indicator and the checking text."),
        updateSettings("settings-update-current", phase: .finished(.upToDate), lastCheck: fixtureCheckDate, note: "Up to date, with the running version."),
        updateSettings("settings-update-newer", phase: .finished(.newerAvailable(fixtureRelease)), lastCheck: fixtureCheckDate,
                       note: "A newer release: version, date, the release-page button and the first four lines of the notes."),
        updateSettings("settings-update-offline", phase: .finished(.couldNotCheck(.offline)), lastCheck: fixtureCheckDate, note: "The check failed because the network is down: the message in the row, no alert."),
        updateSettings("settings-update-no-release", phase: .finished(.couldNotCheck(.noPublicRelease)), lastCheck: fixtureCheckDate,
                       note: "No public release exists yet: a plain statement, no warning symbol, no alert."),
        externalLinksSettings("settings-external-links-empty", hosts: [], note: "Nothing remembered: the clear button is disabled and one line says what will be listed."),
        externalLinksSettings("settings-external-links-hosts", hosts: ["media.example.invalid", "cdn.example.invalid", "live.example.invalid"],
                              note: "Three remembered hosts, read-only; the clear button is enabled."),
        aboutUpdate("about-update-newer", phase: .finished(.newerAvailable(fixtureRelease)), note: "A newer release: the result line and the release-page button under the check button."),
        .init(name: "home-update-notice", group: "home", usesWindowSize: true) { env in
            var built = homeStage(env, .many) { $0.ui.updateNotice = FlayerUpdateNotice(release: fixtureRelease) }
            built.notes.append("The automatic notice at the top of the home screen content, with its two buttons. It is never drawn while media plays.")
            return built
        },
    ]
}
