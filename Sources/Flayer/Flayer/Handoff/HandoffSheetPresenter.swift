import AppKit
import Observation
import SwiftUI

/// Shows the hand-off sheet on the player window whenever the coordinator has a request waiting (or an item no application can take),
/// carries out the answer, and tells the user when a hand-off ran without the panel. Owned by the session.
@MainActor
final class HandoffSheetPresenter {
    private let coordinator: HandoffCoordinator
    private let ui: FlayerUIState
    private let window: @MainActor () -> NSWindow?
    private let services: HandoffSheetServices
    /// The log contributes a display title and records the outcome. It is not proof of a request's origin.
    private let panSouLog: @MainActor () -> PanSouHandoffLog?
    /// The watched cloud folder (its last path component) and whether 下载完成时在首页提醒 is on, as the sheet opens.
    private let watchInfo: @MainActor () -> (folderName: String?, reminds: Bool)
    /// Whether 网盘资源 (and with it the master switch) is on now.
    private let allowsPanSou: @MainActor () -> Bool
    private var isPresenting = false

    init(coordinator: HandoffCoordinator, ui: FlayerUIState, window: @escaping @MainActor () -> NSWindow?,
         services: HandoffSheetServices = HandoffSheetServices(), panSouLog: @escaping @MainActor () -> PanSouHandoffLog? = { nil },
         watchInfo: @escaping @MainActor () -> (folderName: String?, reminds: Bool) = { (nil, true) },
         allowsPanSou: @escaping @MainActor () -> Bool = { FlayerPreferencesStore.shared.value.allowsVod(.panSou) }) {
        self.coordinator = coordinator
        self.ui = ui
        self.window = window
        self.services = services
        self.panSouLog = panSouLog
        self.watchInfo = watchInfo
        self.allowsPanSou = allowsPanSou
    }

    /// Starts following the coordinator. Safe to call once.
    func start() {
        coordinator.didHandOffWithoutAsking = { [weak self] outcome, kind, target in
            self?.announce(outcome, kind: kind, target: target)
        }
        follow()
    }

    private func follow() {
        withObservationTracking {
            _ = coordinator.pending
            _ = coordinator.unhandled.count
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.present()
                self?.follow()
            }
        }
        present()
    }

    // MARK: Messages

    /// The one line that says a hand-off happened without asking, or what went wrong with it.
    static func message(for outcome: HandoffOutcome, kind: HandoffItem.Kind, target: HandoffTarget) -> (text: String, symbol: String) {
        switch outcome {
        case .handedOff(let application, _):
            let raw: String
            switch target.method {
            case .openDirectly: raw = FL("已交给 \(verbatim: application)")
            case .copyAndOpen: raw = FL("已复制，在 \(verbatim: application) 里粘贴")
            case .revealAndOpen: raw = FL("已在访达中选中，拖进 \(verbatim: application)")
            }
            return (FlayerAppNameSpacing.format(raw, appName: application), "arrow.up.forward.app")
        case .noApplicationFound(let message): return (message, "exclamationmark.triangle")
        case .failed(let error): return (error.message, "exclamationmark.triangle")
        }
    }

    private func announce(_ outcome: HandoffOutcome, kind: HandoffItem.Kind, target: HandoffTarget) {
        let line = Self.message(for: outcome, kind: kind, target: target)
        ui.showOSD(line.text, symbol: line.symbol)
    }

    // MARK: Sheet

    /// Effective origin for a single request or batch: `.inApp` only when every request in the batch came from inside Flayer.
    static func sheetOrigin(for requests: [HandoffRequest]) -> HandoffOrigin {
        !requests.isEmpty && requests.allSatisfy { $0.origin == .inApp } ? .inApp : .external
    }

    private func present() {
        guard !isPresenting else { return }
        if let request = coordinator.pending {
            // A 网盘资源 request has a sheet of its own, with its own title: it is never listed with others.
            let info = panSouInfo(for: request)
            let batch = request.isPanSou ? [request] : coordinator.pendingBatch
            run(request: request, items: batch.map(\.item), shown: batch.map(\.id), candidates: request.candidates,
                preselected: request.preselected, origin: Self.sheetOrigin(for: batch), unhandled: false, panSou: info)
        } else if let first = coordinator.unhandled.first {
            // The no-client API resolves the entire list. In a mixed batch use the safe card (title and count), never the
            // ordinary share-link rows, and remember the whole displayed batch to fence off requests arriving after presentation.
            let requests = coordinator.unhandled
            let share = requests.first(where: \.isPanSou) ?? first
            let items = [share.item] + requests.filter { $0.id != share.id }.map(\.item)
            run(request: share, items: items, shown: requests.map(\.id), candidates: [], preselected: nil,
                origin: Self.sheetOrigin(for: requests), unhandled: true, panSou: panSouInfo(for: share))
        }
    }

    /// What the sheet shows of a request the 影视 detail handed over; nil for every other request.
    func panSouInfo(for request: HandoffRequest) -> PanSouSheetInfo? {
        guard request.isPanSou else { return nil }
        let watch = watchInfo()
        // No title in the log (not recorded, reset or evicted): still use the safe PanSou
        // card, with no link or extraction code on screen and no option to skip confirmation.
        let title = panSouLog()?.entry(request.id)?.title ?? FL("网盘资源")
        return PanSouSheetInfo(title: title, hasExtractionCode: request.extractionCode != nil,
                               watch: HandoffPanSouRules.watchState(cloudFolderName: watch.folderName, reminds: watch.reminds))
    }

    private func run(request: HandoffRequest, items: [HandoffItem], shown: [UUID], candidates: [HandoffTarget], preselected: HandoffTarget?,
                     origin: HandoffOrigin, unhandled: Bool, panSou: PanSouSheetInfo? = nil) {
        isPresenting = true
        let services = services
        let designed = unhandled ? Self.noApplicationHeight : Self.confirmHeight
        Task { @MainActor in
            // A request from outside the application (a link, the Services menu) must be seen.
            if origin == .external { NSApp.activate(ignoringOtherApps: true) }
            let width = FlayerMetrics.handoffSheetWidth
            let height = Self.openingHeight(items: items, candidates: candidates, preselected: preselected, services: services,
                                            designed: designed, screenHeight: Self.visibleScreenHeight(of: window()), origin: origin, panSou: panSou)
            let decision: HandoffSheetDecision? = await FlayerDialog.run(window: window(), width: width) { finish in
                Self.sheet(HandoffConfirmSheet(items: items, candidates: candidates, preselected: preselected, services: services, origin: origin, panSou: panSou, finish: finish),
                           height: height)
            }
            await answer(decision, request: request, shown: shown, unhandled: unhandled)
            isPresenting = false
            present()
        }
    }

    /// The sheet as it is shown, at the height it opens at.
    static func sheet(_ sheet: HandoffConfirmSheet, height: CGFloat) -> some View { sheet.roomDialogHeight(least: height) }

    func answer(_ decision: HandoffSheetDecision?, request: HandoffRequest, shown: [UUID], unhandled: Bool) async {
        let isPanSou = request.isPanSou
        // In particular, cancelBatch clears the coordinator's current head: never let a late close cancel a different sheet.
        if unhandled {
            guard coordinator.unhandled.contains(where: { $0.id == request.id }),
                  coordinator.unhandled.map(\.id) == shown else { return }
        } else {
            guard coordinator.pending?.id == request.id, shown.contains(request.id) else { return }
        }
        switch (decision, unhandled) {
        case (.confirm(let target, let remember)?, false):
            let kind = coordinator.pending?.item.kind ?? .magnet
            // External requests and 网盘资源 shares never set "without asking": they are confirmed every time.
            let allowsRemember = !isPanSou && request.origin == .inApp
            let outcome = await coordinator.confirmBatch(target: target, rememberChoice: allowsRemember ? remember : false, shown: shown)
            if let outcome, case .failed = outcome {
                let line = Self.message(for: outcome, kind: kind, target: target)
                ui.showOSD(line.text, symbol: line.symbol)
            }
            if isPanSou { notePanSouResult(of: request.id) }
        case (.fallback?, true):
            let copied = coordinator.unhandled.contains { $0.item.kind != .torrentFile }
            let outcome = coordinator.resolveUnhandled()
            if copied, outcome != nil { ui.showOSD(FL("已复制到剪贴板"), symbol: "doc.on.doc") }
            if isPanSou { notePanSouResult(of: request.id) }
        case (_, true):
            coordinator.dismissUnhandled()
            if isPanSou { notePanSouResult(of: request.id) }
        case (_, false):
            coordinator.cancelBatch(shown: shown)
            if isPanSou { panSouLog()?.setPhase(.cancelled, for: request.id) }
        }
    }

    /// Writes into the log what the coordinator recorded of a 网盘资源 request after its sheet was answered. A hand-off is only the
    /// local result; `nil` (nothing recorded) is not a failure: the request was refused because 网盘资源 went off while the sheet was
    /// open, which is the same as a cancellation, and says nothing.
    func notePanSouResult(of id: UUID) {
        guard let log = panSouLog() else { return }
        if let outcome = coordinator.outcome(for: id) {
            log.setPhase(PanSouHandoffLog.Phase(outcome: outcome), for: id)
        } else if !allowsPanSou() {
            log.setPhase(.cancelled, for: id)
        }
    }

    /// The height the sheet opens at, fixed for as long as it is shown: the largest its content needs in any state the user can
    /// switch to (the local method with each application, the cloud method), because the notes differ in length and the
    /// "without asking" row must never slide under the fold or start a scroller.
    static func openingHeight(items: [HandoffItem], candidates: [HandoffTarget], preselected: HandoffTarget?,
                              services: HandoffSheetServices, designed: CGFloat, screenHeight: CGFloat = 800,
                              origin: HandoffOrigin = .inApp, panSou: PanSouSheetInfo? = nil) -> CGFloat {
        var states: [HandoffTarget?] = [preselected]
        states += candidates.filter { $0.kind == .bitTorrentClient }
        if let cloud = candidates.first(where: { $0.kind == .cloudDrive }) { states.append(cloud) }
        let heights = states.map { state -> CGFloat in
            let probe = HandoffConfirmSheet(items: items, candidates: candidates, preselected: state, services: services, origin: origin, panSou: panSou, finish: { _ in })
            return sheetHeight(of: probe, designed: designed, screenHeight: screenHeight)
        }
        return heights.max() ?? designed
    }

    /// The visible height of the screen `window` is on (the main screen when it is on none).
    static func visibleScreenHeight(of window: NSWindow?) -> CGFloat {
        (window?.screen ?? NSScreen.main)?.visibleFrame.height ?? 800
    }

    /// The height the sheet opens at: the one its content needs (the footer sits right under the last group, whatever the language),
    /// never taller than the visible screen (`screenHeight` is the screen's visible height, the title bar included). The designed height is used only when the content cannot be measured.
    static func sheetHeight<Content: View>(of sheet: Content, designed: CGFloat, screenHeight: CGFloat = 800) -> CGFloat {
        let width = FlayerMetrics.handoffSheetWidth
        guard let fitted = FlayerUtilityWindows.fittingHeight(of: sheet, width: width).map({ $0 - FlayerUtilityWindows.titleBarHeight }) else { return designed }
        return min(fitted, max(designed, screenHeight - FlayerUtilityWindows.titleBarHeight))
    }

    /// The heights the sheet is designed at: what it opens at when its content cannot be measured.
    static let confirmHeight: CGFloat = 420
    static let noApplicationHeight: CGFloat = 360
}
