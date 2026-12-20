import Combine
import SwiftUI

extension FlayerMetrics {
    /// The width of the popover of the offline prefetch of a series.
    static let offlinePopoverWidth: CGFloat = 300
}

// MARK: - Rules

enum OfflinePrefetchPopoverRules {
    /// A change of the count is written to the policy this long after the last step.
    static let debounce: Duration = .milliseconds(400)
    /// The skeleton bars show only when reading the policy takes this long.
    static let skeletonDelay: Duration = .milliseconds(600)
    static let countRange = 0...12

    /// Whether the "离线预取…" menu item exists: offline prefetch is on, the page is a series and the episode the card plays is at a saved
    /// WebDAV server (whatever its grant: an ungranted server shows the "not allowed" page).
    static func isOffered(preferences: FlayerPreferences, kind: TitleDetailKind, episodeURL: URL?) -> Bool {
        guard preferences.allowsLocal(.offlinePrefetch), kind == .series, let episodeURL else { return false }
        return OfflineGrantRules.server(containing: episodeURL, in: preferences.webDAVServers) != nil
    }

    /// The label of the step row: 0 names "no prefetch", 1 to 12 the count.
    static func countLabel(_ count: Int) -> String {
        count <= 0 ? FL("不预取后面的集") : FL("预取后面 \(count) 集")
    }

    /// The value the stepper reads out.
    static func countValue(_ count: Int) -> String { FL("\(count) 集") }

    /// What the page decides after reading the policy and the inventory.
    enum Loaded: Equatable {
        case notAllowed
        case unsupported(String)
        case ready(policy: OfflineEpisodePolicy, stored: Int)
    }

    /// The part of the data that comes from the model; the run comes from the controller.
    struct Base: Equatable {
        var serverName: String
        var phase: OfflinePrefetchPopoverData.Phase = .loading
        var skeletonVisible = false
        var count = 0
        var includesCaptions = false
        var storedCount = 0
        var writeError: String?
    }

    /// The popover's data from the model's part, the controller's run of this series and whether another series is fetching.
    static func data(_ base: Base, job: OfflineEpisodesController.Job?, titleKey: String, busyElsewhere: Bool) -> OfflinePrefetchPopoverData {
        var data = OfflinePrefetchPopoverData(serverName: base.serverName, phase: base.phase, skeletonVisible: base.skeletonVisible,
                                              count: base.count, includesCaptions: base.includesCaptions, writeError: base.writeError)
        let own = job?.titleKey == titleKey ? job : nil
        let otherRuns = job?.isRunning == true && job?.titleKey != titleKey
        if busyElsewhere || otherRuns {
            data.status = .busy
        } else if let own, own.isRunning, own.selected > 0 {
            data.status = .running(current: min(own.done + 1, own.selected), total: own.selected)
        } else if let own, own.skipped.count > 0 || own.failure != nil {
            let reason = own.firstReason?.errorDescription ?? ""
            data.status = .partial(count: max(own.skipped.count, 1), reason: reason)
        } else if base.storedCount > 0 {
            data.status = .stored(base.storedCount)
        }
        return data
    }

    /// The single-line status text; the popover shows the partial reason separately instead.
    static func text(_ status: OfflinePrefetchPopoverData.Status) -> String? {
        switch status {
        case .none: return nil
        case .busy: return FL("另一部剧正在预取，完成后再开始这部。")
        case .running(let current, let total): return FL("正在存到本机：第 \(current) / \(total) 集")
        case .partial(let count, let reason): return FL("有 \(count) 集没有存成：\(verbatim: reason)")
        case .stored(let count): return FL("已存到本机 \(count) 集")
        }
    }

    struct ReasonLines: Equatable {
        let heading: String
        let reason: String?

        // This set classifies backend text; it is not translated or shown as a string.
        private static let terminalMarks: Set<UInt32> = [0x002E, 0x3002, 0x0021, 0x003F, 0xFF01, 0xFF1F, 0x2026]

        init(heading: String, reason: String) {
            self.heading = heading
            let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
            // The backend provides short error descriptions. Give an unfinished description the same
            // sentence stop as the localized heading, but keep existing punctuation and omit absent reasons.
            if let last = trimmed.last {
                let scalars = last.unicodeScalars
                let endsInStop = scalars.count == 1 && (scalars.first.map { Self.terminalMarks.contains($0.value) } ?? false)
                self.reason = endsInStop ? trimmed : trimmed + String(heading.suffix(1))
            } else {
                self.reason = nil
            }
        }
    }

    static func partialLines(count: Int, reason: String) -> ReasonLines {
        ReasonLines(heading: FL("有 \(count) 集没有存成。"), reason: reason)
    }

    static func unsupportedLines(reason: String) -> ReasonLines {
        ReasonLines(heading: FL("这部剧暂时不能离线预取。"), reason: reason)
    }

    /// A step that changes the policy: the count and the caption switch (which needs a count).
    static func policy(count: Int, includesCaptions: Bool) -> OfflineEpisodePolicy {
        let n = min(max(count, countRange.lowerBound), countRange.upperBound)
        return OfflineEpisodePolicy(nextCount: n, includeSelectedCaptions: n > 0 && includesCaptions)
    }
}

// MARK: - Data, actions

struct OfflinePrefetchPopoverData: Equatable {
    enum Phase: Equatable {
        case loading
        case ready
        case notAllowed
        case unsupported(String)
    }

    enum Status: Equatable {
        case none
        case busy
        case running(current: Int, total: Int)
        case partial(count: Int, reason: String)
        case stored(Int)
    }

    var serverName: String
    var phase: Phase = .loading
    var skeletonVisible = false
    var count = 0
    var includesCaptions = false
    var status: Status = .none
    /// The text under the step row when writing the policy failed.
    var writeError: String?
}

struct OfflinePrefetchPopoverActions {
    var setCount: (Int) -> Void = { _ in }
    var setIncludesCaptions: (Bool) -> Void = { _ in }
    var stop: () -> Void = {}
    var manage: () -> Void = {}
    var openServerSettings: () -> Void = {}
}

// MARK: - Body

/// The popover's content: the step row, the caption switch, the status line and the way to the management sheet.
struct OfflinePrefetchPopoverBody: View {
    let data: OfflinePrefetchPopoverData
    var actions = OfflinePrefetchPopoverActions()
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerTextScale) private var textScale
    @FocusState private var stepperFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.md) {
            VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                Text(FL("离线预取")).flayerFont(.headline).foregroundStyle(FlayerPalette.textPrimary).accessibilityAddTraits(.isHeader)
                if !data.serverName.isEmpty {
                    Text(FL("来自“\(verbatim: data.serverName)”")).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            content
        }
        .padding(FlayerSpace.lg)
        .frame(width: FlayerMetrics.widened(FlayerMetrics.offlinePopoverWidth, scale: textScale), alignment: .leading)
        .animation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion), value: data)
    }

    @ViewBuilder private var content: some View {
        switch data.phase {
        case .loading:
            VStack(alignment: .leading, spacing: FlayerSpace.md) {
                ForEach(0..<2, id: \.self) { index in
                    RoundedRectangle(cornerRadius: FlayerRadius.xs, style: .continuous).fill(FlayerPalette.quietFill)
                        .frame(height: 14).frame(maxWidth: index == 1 ? 200 : .infinity, alignment: .leading)
                }
            }
            .opacity(data.skeletonVisible ? 1 : 0)
            .accessibilityHidden(true)
        case .notAllowed:
            Text(FL("“\(verbatim: data.serverName)”还没有允许把整个文件存到本机。"))
                .flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary).fixedSize(horizontal: false, vertical: true)
            FlayerPillButton(title: FL("服务器设置…"), style: .secondary, size: .compact, action: actions.openServerSettings)
        case .unsupported(let reason):
            reasonLines(OfflinePrefetchPopoverRules.unsupportedLines(reason: reason), tint: FlayerPalette.textSecondary)
        case .ready:
            ready
        }
    }

    private var ready: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.md) {
            Divider().overlay(FlayerPalette.hairline)
            FlayerFormRow(OfflinePrefetchPopoverRules.countLabel(data.count), layout: .inline) {
                Stepper(FL("预取的集数"), value: Binding(get: { data.count }, set: actions.setCount), in: OfflinePrefetchPopoverRules.countRange)
                    .labelsHidden()
                    .focused($stepperFocused)
                    .onAppear { stepperFocused = true }
                    .accessibilityLabel(FL("预取的集数"))
                    .accessibilityValue(OfflinePrefetchPopoverRules.countValue(data.count))
            }
            if let error = data.writeError { FlayerFormMessage(text: error) }
            FlayerToggleRow(title: FL("包含已选的字幕"), subtitle: FL("在你所选字幕的文件夹里找后续几集的字幕，一起存下来。"),
                            isOn: Binding(get: { data.includesCaptions }, set: actions.setIncludesCaptions))
                .disabled(data.count == 0)
            Divider().overlay(FlayerPalette.hairline)
            statusArea
            FlayerPillButton(title: FL("管理离线剧集…"), style: .ghost, size: .compact, action: actions.manage)
                // The ghost pill has no fill, so its label lines up with the text above: the pill's own side padding hangs out to the left.
                .padding(.leading, -FlayerMetrics.chipPadding)
        }
    }

    @ViewBuilder private var statusArea: some View {
        if data.status != .none {
            VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                switch data.status {
                case .running(let current, let total):
                    FlayerProgressBar(fraction: total > 0 ? Double(current - 1) / Double(total) : 0)
                    if let text = OfflinePrefetchPopoverRules.text(data.status) {
                        ViewThatFits(in: .horizontal) {
                            HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.sm) {
                                statusLine(text, tint: FlayerPalette.textSecondary).fixedSize()
                                Spacer(minLength: FlayerSpace.sm)
                                stopButton
                            }
                            VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                                statusLine(text, tint: FlayerPalette.textSecondary)
                                stopButton
                            }
                        }
                    }
                case .partial(let count, let reason):
                    Label {
                        reasonLines(OfflinePrefetchPopoverRules.partialLines(count: count, reason: reason), tint: FlayerPalette.warningText)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(FlayerPalette.warning).accessibilityHidden(true)
                    }
                    .flayerFont(.cardCaption)
                default:
                    if let text = OfflinePrefetchPopoverRules.text(data.status) {
                        statusLine(text, tint: FlayerPalette.textSecondary)
                    }
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.updatesFrequently)
        }
    }

    private var stopButton: some View {
        FlayerPillButton(title: FL("停止"), style: .secondary, size: .compact, action: actions.stop)
            .fixedSize(horizontal: true, vertical: false)
    }

    private func statusLine(_ text: String, tint: some ShapeStyle) -> some View {
        Text(text).flayerFont(.cardCaption).foregroundStyle(tint).fixedSize(horizontal: false, vertical: true)
    }

    private func reasonLines(_ lines: OfflinePrefetchPopoverRules.ReasonLines, tint: some ShapeStyle) -> some View {
        VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
            statusLine(lines.heading, tint: tint)
            if let reason = lines.reason { statusLine(reason, tint: tint) }
        }
    }
}

// MARK: - Model

/// What the popover needs from the service. Tests pass fakes; `OfflinePrefetchPopoverLive` passes the controller.
struct OfflinePrefetchBackend {
    var load: () async -> OfflinePrefetchPopoverRules.Loaded
    var setPolicy: (OfflineEpisodePolicy) async throws -> Void
    /// Starts fetching the episodes after the card's episode (fire and forget).
    var retain: () -> Void
    /// Whether a run of this series is going or ended with a failure: a changed policy ends a run that is going, and the user adjusting
    /// the count after a partial failure asks for another try (3.3).
    var needsRestart: () -> Bool = { false }
    var stop: () -> Void
    var sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
}

@MainActor
final class OfflinePrefetchPopoverModel: ObservableObject {
    @Published private(set) var base: OfflinePrefetchPopoverRules.Base
    private let backend: OfflinePrefetchBackend
    private var committed = OfflineEpisodePolicy()
    private var pending: Task<Void, Never>?
    private var skeleton: Task<Void, Never>?

    init(serverName: String, backend: OfflinePrefetchBackend) {
        self.base = .init(serverName: serverName)
        self.backend = backend
    }

    deinit { pending?.cancel(); skeleton?.cancel() }

    /// Reads the policy and the stored copies. The skeleton shows only if it takes more than 0.6 seconds.
    func start() async {
        skeleton = Task { [weak self] in
            guard let self else { return }
            do { try await self.backend.sleep(OfflinePrefetchPopoverRules.skeletonDelay) } catch { return }
            if self.base.phase == .loading { self.base.skeletonVisible = true }
        }
        let loaded = await backend.load()
        skeleton?.cancel()
        base.skeletonVisible = false
        switch loaded {
        case .notAllowed: base.phase = .notAllowed
        case .unsupported(let reason): base.phase = .unsupported(reason)
        case .ready(let policy, let stored):
            committed = policy
            base.count = policy.nextCount
            base.includesCaptions = policy.includeSelectedCaptions
            base.storedCount = stored
            base.phase = .ready
        }
    }

    /// The stepper moved: the new count shows at once and is written to the policy 0.4 seconds after the last step.
    func setCount(_ count: Int) {
        let next = min(max(count, OfflinePrefetchPopoverRules.countRange.lowerBound), OfflinePrefetchPopoverRules.countRange.upperBound)
        guard next != base.count else { return }
        base.count = next
        base.writeError = nil
        schedule()
    }

    func setIncludesCaptions(_ on: Bool) {
        guard on != base.includesCaptions else { return }
        base.includesCaptions = on
        base.writeError = nil
        schedule()
    }

    func stop() { backend.stop() }

    /// The stored count was read again (a run ended).
    func updateStored(_ count: Int) { base.storedCount = count }

    private func schedule() {
        pending?.cancel()
        pending = Task { [weak self] in
            guard let self else { return }
            do { try await self.backend.sleep(OfflinePrefetchPopoverRules.debounce) } catch { return }
            guard !Task.isCancelled else { return }
            await self.commit()
        }
    }

    private func commit() async {
        let wanted = OfflinePrefetchPopoverRules.policy(count: base.count, includesCaptions: base.includesCaptions)
        guard wanted != committed else { return }
        do {
            try await backend.setPolicy(wanted)
            let before = committed
            committed = wanted
            base.includesCaptions = wanted.includeSelectedCaptions
            // The step from none to some starts the fetch at once (3.4). A changed policy also ends a run that is going on, and a count
            // adjusted after a partial failure asks for another try (3.3): both start again.
            if wanted.nextCount >= 1, before.nextCount == 0 || backend.needsRestart() { backend.retain() }
        } catch {
            base.count = committed.nextCount
            base.includesCaptions = committed.includeSelectedCaptions
            base.writeError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    /// Waits for the write that is scheduled (tests).
    func settled() async { await pending?.value }
}

// MARK: - Live

/// The popover over a session: the controller's run and the service behind the model. The only place of this file that touches the session.
@MainActor struct OfflinePrefetchPopoverLive: View {
    let session: FlayerSession
    let title: TitleDetailLocal
    /// The episode the card's main button plays next.
    let target: TitleDetailFile
    /// Closes the popover (before the management sheet or the settings open).
    let close: () -> Void
    @StateObject private var model: OfflinePrefetchPopoverModel

    init(session: FlayerSession, title: TitleDetailLocal, target: TitleDetailFile, close: @escaping () -> Void) {
        self.session = session
        self.title = title
        self.target = target
        self.close = close
        let name = OfflineGrantRules.server(containing: target.url, in: (session.attachedPreferences ?? .shared).value.webDAVServers)?.name ?? ""
        session.offline.remember(title)
        _model = StateObject(wrappedValue: OfflinePrefetchPopoverModel(serverName: name,
            backend: Self.backend(controller: session.offline, title: title, target: target)))
    }

    static func backend(controller: OfflineEpisodesController, title: TitleDetailLocal, target: TitleDetailFile) -> OfflinePrefetchBackend {
        let url = target.url, mediaID = target.id
        return OfflinePrefetchBackend(
            load: { @MainActor in
                do {
                    let (_, source) = try controller.grant(for: url)
                    try source.check(.init(mediaID: mediaID, url: url), allowingPageID: true)
                    let policy = try await controller.policy(for: title, playing: url)
                    return .ready(policy: policy, stored: await controller.storedCount(for: title, playing: url))
                } catch let error as OfflineEpisodeError {
                    if error == .permissionRequired { return .notAllowed }
                    return .unsupported(error.errorDescription ?? "")
                } catch {
                    return .unsupported(error.localizedDescription)
                }
            },
            setPolicy: { @MainActor in try await controller.setPolicy($0, for: title, playing: url) },
            retain: { @MainActor in controller.retain(title: title, playing: url) },
            needsRestart: { @MainActor in
                guard let job = controller.job, job.titleKey == title.titleKey else { return false }
                return job.isRunning || !job.skipped.isEmpty || job.failure != nil
            },
            stop: { @MainActor in controller.stop() })
    }

    var body: some View {
        let controller = session.offline
        let revision = controller.revision
        OfflinePrefetchPopoverBody(
            data: OfflinePrefetchPopoverRules.data(model.base, job: controller.job, titleKey: title.titleKey,
                                                   busyElsewhere: controller.busyTitleKeys.contains(title.titleKey)),
            actions: OfflinePrefetchPopoverActions(
                setCount: model.setCount, setIncludesCaptions: model.setIncludesCaptions, stop: model.stop,
                manage: { close(); OfflineEpisodesSheet.present(session: session, window: session.window) },
                openServerSettings: { close(); session.onShowSettings?(.network) }))
            .task { await model.start() }
            // The status line is not read out episode by episode; the end of a run is announced once (3.7).
            .onChange(of: controller.job?.isRunning == true) { wasRunning, isRunning in
                guard wasRunning, !isRunning else { return }
                Task { @MainActor in
                    let stored = await controller.storedCount(for: title, playing: target.url)
                    guard stored > 0 else { return }
                    AccessibilityNotification.Announcement(OfflinePrefetchPopoverRules.text(.stored(stored)) ?? "").post()
                }
            }
            .task(id: revision) {
                guard revision > 0, model.base.phase == .ready else { return }
                model.updateStored(await controller.storedCount(for: title, playing: target.url))
            }
    }
}

// MARK: - Fixture

/// The states of the render surfaces and the tests: data only, no service, no session.
enum OfflinePrefetchPopoverFixture {
    static let server = "Home WebDAV"

    static func authorized(count: Int = 2, stored: Int = 3, status: OfflinePrefetchPopoverData.Status? = nil, includesCaptions: Bool = false) -> OfflinePrefetchPopoverData {
        var data = OfflinePrefetchPopoverData(serverName: server, phase: .ready, count: count, includesCaptions: includesCaptions)
        data.status = status ?? (stored > 0 ? .stored(stored) : .none)
        return data
    }

    static func running() -> OfflinePrefetchPopoverData { authorized(status: .running(current: 1, total: 2)) }

    static func partial() -> OfflinePrefetchPopoverData {
        authorized(status: .partial(count: 1, reason: OfflineEpisodeError.quota.errorDescription ?? ""))
    }

    static func notAllowed() -> OfflinePrefetchPopoverData { OfflinePrefetchPopoverData(serverName: server, phase: .notAllowed) }

    static func unsupported() -> OfflinePrefetchPopoverData {
        OfflinePrefetchPopoverData(serverName: server, phase: .unsupported(OfflineEpisodeError.unsupported.errorDescription ?? ""))
    }
}
