import AppKit
import Observation
import SwiftUI

// 设置 › 网络 › 网络视频缓存: settings section over RemoteCacheSettingsModel (spec section 5).

/// Usage readout state for the network video cache section.
enum RemoteCacheUsageState: Equatable, Sendable {
    /// Initial async query has not completed yet.
    case unknown
    /// Query completed and 0 bytes are cached on disk.
    case empty
    /// Query completed with cached bytes on disk.
    case used(bytes: Int64, videos: Int)

    static func from(bytes: Int64, videos: Int) -> RemoteCacheUsageState {
        bytes > 0 ? .used(bytes: bytes, videos: max(0, videos)) : .empty
    }
}

/// Pure, testable presentation model for the 网络视频缓存 section.
struct RemoteCacheSettingsDisplay: Equatable {
    static let gib: Int64 = 1024 * 1024 * 1024
    /// Spec 5.1 choices: 2, 4, 8, 16, 32 GB (a subset of RemoteCacheSettingsModel.capacityChoices).
    static let standardCapGiB: [Int64] = [2, 4, 8, 16, 32]
    static let standardCapacityChoices: [Int64] = standardCapGiB.map { $0 * gib }

    var isEnabled: Bool
    var capacityBytes: Int64
    var usage: RemoteCacheUsageState
    var isBusy: Bool = false
    var clearedNotice: Bool = false

    /// Formats any byte count (used, cap, picker choice, or clear-alert size) with one binary formatter
    /// (`FlayerFileFacts.memorySize`, base 1024) so used == cap always displays equal numbers on both sides
    /// and matches the progress bar fraction computed from the same byte values.
    static func formatBytes(_ bytes: Int64) -> String {
        FlayerFileFacts.memorySize(max(0, bytes))
    }

    /// Formats a capacity cap using the single shared binary formatter.
    static func capacityLabel(for bytes: Int64) -> String {
        formatBytes(bytes)
    }

    /// Picker choices: always the five spec options (2, 4, 8, 16, 32 GB); a stored value outside them
    /// is included in ascending order so it is shown as it is and replaced on the next user selection.
    var capacityItems: [(Int64, String)] {
        var values = Self.standardCapacityChoices
        if !values.contains(capacityBytes) {
            values.append(capacityBytes)
            values.sort()
        }
        return values.map { ($0, Self.capacityLabel(for: $0)) }
    }

    /// Progress bar fraction when usage is known and non-empty; nil hides the bar.
    var usageFraction: Double? {
        guard case .used(let bytes, _) = usage, bytes > 0, capacityBytes > 0 else { return nil }
        return min(1, max(0, Double(bytes) / Double(capacityBytes)))
    }

    /// Trailing text of the 已使用 row.
    var usageText: String {
        switch usage {
        case .unknown:
            return FL("正在计算…")
        case .empty:
            return FL("没有缓存")
        case .used(let bytes, let videos):
            let used = Self.formatBytes(bytes)
            let cap = Self.capacityLabel(for: capacityBytes)
            // Singular form for languages where 1 video differs from plural (matches FlayerAccountsPane).
            return videos == 1
                ? FL("\(verbatim: used) / \(verbatim: cap) · 1 个视频")
                : FL("\(verbatim: used) / \(verbatim: cap) · \(videos) 个视频")
        }
    }

    /// Combined VoiceOver label for the 已使用 row (spec 5.5).
    var usageAccessibilityLabel: String {
        switch usage {
        case .unknown:
            return FL("已使用，正在计算…")
        case .empty:
            return FL("已使用，没有缓存")
        case .used(let bytes, let videos):
            let used = Self.formatBytes(bytes)
            let cap = Self.capacityLabel(for: capacityBytes)
            return videos == 1
                ? FL("已使用，\(verbatim: used) / \(verbatim: cap)，1 个视频")
                : FL("已使用，\(verbatim: used) / \(verbatim: cap)，\(videos) 个视频")
        }
    }

    /// Clear button is enabled whenever cached bytes exist and no operation is in flight, even when caching is switched off.
    var canClear: Bool {
        guard !isBusy, case .used(let bytes, _) = usage else { return false }
        return bytes > 0
    }

    var clearAlertTitle: String { FL("清除网络视频缓存？") }

    var clearAlertInformative: String {
        let bytes: Int64
        if case .used(let used, _) = usage { bytes = used } else { bytes = 0 }
        return FL("将删除 \(verbatim: Self.formatBytes(bytes)) 已缓存的视频片段。正在播放的视频不受影响；以后再打开时会重新下载。")
    }
}

/// Injectable stand-in for snapshots and unit tests so fixtures never touch a real cache folder or modal alert.
@MainActor
struct RemoteCacheSettingsEnvironment {
    var initialEnabled: Bool?
    var initialCapacityBytes: Int64?
    /// Non-nil seeds the usage state directly without running an automatic refresh on appear (used by snapshots).
    var seededUsage: RemoteCacheUsageState?
    var initialClearedNotice: Bool = false
    /// Custom async usage provider; nil delegates to `RemoteCacheSettingsModel`.
    var fetchUsage: (() async -> (bytes: Int64, videos: Int))?
    /// Custom async clear provider; nil delegates to `RemoteCacheSettingsModel`.
    var clearCache: (() async -> (bytes: Int64, videos: Int))?
    /// Confirmation hook returning true to proceed; nil runs the native NSAlert.
    var confirmClear: ((String, String) -> Bool)?

    static func standIn(
        enabled: Bool = true,
        capacityBytes: Int64 = FlayerPreferences.defaultRemoteCacheCapacity,
        usage: RemoteCacheUsageState,
        clearedNotice: Bool = false,
        confirms: Bool = true
    ) -> RemoteCacheSettingsEnvironment {
        final class Box {
            var usage: RemoteCacheUsageState
            init(_ usage: RemoteCacheUsageState) { self.usage = usage }
        }
        let box = Box(usage)
        return RemoteCacheSettingsEnvironment(
            initialEnabled: enabled,
            initialCapacityBytes: capacityBytes,
            seededUsage: usage,
            initialClearedNotice: clearedNotice,
            fetchUsage: {
                switch box.usage {
                case .used(let bytes, let videos): return (bytes, videos)
                case .empty, .unknown: return (0, 0)
                }
            },
            clearCache: {
                box.usage = .empty
                return (0, 0)
            },
            confirmClear: { _, _ in confirms }
        )
    }
}

/// Thin view-model layer over `RemoteCacheSettingsModel` (or a test/snapshot environment).
@MainActor
@Observable
final class RemoteCacheSettingsController {
    @ObservationIgnored private let model: RemoteCacheSettingsModel?
    @ObservationIgnored private let environment: RemoteCacheSettingsEnvironment?

    private var standInEnabled: Bool
    private var standInCapacityBytes: Int64
    private(set) var usage: RemoteCacheUsageState
    private(set) var isBusy = false
    private(set) var clearedNotice: Bool
    private var hasLoaded: Bool

    init(model: RemoteCacheSettingsModel? = nil, environment: RemoteCacheSettingsEnvironment? = nil) {
        self.model = model
        self.environment = environment
        self.standInEnabled = environment?.initialEnabled ?? model?.isEnabled ?? true
        self.standInCapacityBytes = environment?.initialCapacityBytes ?? model?.capacityBytes ?? FlayerPreferences.defaultRemoteCacheCapacity
        if let seeded = environment?.seededUsage {
            self.usage = seeded
            self.hasLoaded = true
        } else {
            self.usage = .unknown
            self.hasLoaded = false
        }
        self.clearedNotice = environment?.initialClearedNotice ?? false
    }

    var isEnabled: Bool {
        get {
            if environment?.initialEnabled != nil { return standInEnabled }
            return model?.isEnabled ?? standInEnabled
        }
        set {
            if environment?.initialEnabled != nil {
                standInEnabled = newValue
            } else if let model {
                model.isEnabled = newValue
            } else {
                standInEnabled = newValue
            }
        }
    }

    var capacityBytes: Int64 {
        get {
            if environment?.initialCapacityBytes != nil { return standInCapacityBytes }
            return model?.capacityBytes ?? standInCapacityBytes
        }
        set {
            let clamped = max(0, newValue)
            if environment?.initialCapacityBytes != nil {
                standInCapacityBytes = clamped
            } else if let model {
                model.capacityBytes = clamped
            } else {
                standInCapacityBytes = clamped
            }
        }
    }

    var display: RemoteCacheSettingsDisplay {
        RemoteCacheSettingsDisplay(
            isEnabled: isEnabled,
            capacityBytes: capacityBytes,
            usage: usage,
            isBusy: isBusy || (model?.isBusy ?? false),
            clearedNotice: clearedNotice
        )
    }

    /// Refreshes usage on pane appear unless seeded for a snapshot.
    func refreshOnAppear() async {
        guard environment?.seededUsage == nil else { return }
        await refresh()
    }

    func refresh() async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        let bytes: Int64
        let videos: Int
        if let fetch = environment?.fetchUsage {
            let result = await fetch()
            bytes = result.bytes
            videos = result.videos
        } else if let model {
            await model.refresh()
            let summary = model.usageSummary
            bytes = summary.used
            videos = summary.videos
        } else {
            bytes = 0
            videos = 0
        }
        usage = .from(bytes: bytes, videos: videos)
        hasLoaded = true
        if bytes > 0 { clearedNotice = false }
    }

    /// Runs confirmation alert and, if accepted, clears the cache and reveals the inline cleared note.
    @discardableResult
    func requestClear() async -> Bool {
        let current = display
        guard current.canClear else { return false }
        let confirmed: Bool
        if let confirm = environment?.confirmClear {
            confirmed = confirm(current.clearAlertTitle, current.clearAlertInformative)
        } else {
            confirmed = Self.runClearConfirmationAlert(title: current.clearAlertTitle, informative: current.clearAlertInformative)
        }
        guard confirmed else { return false }
        await performClear()
        return true
    }

    private func performClear() async {
        isBusy = true
        defer { isBusy = false }
        let bytes: Int64
        let videos: Int
        if let clear = environment?.clearCache {
            let result = await clear()
            bytes = result.bytes
            videos = result.videos
        } else if let model {
            await model.clear()
            let summary = model.usageSummary
            bytes = summary.used
            videos = summary.videos
        } else {
            bytes = 0
            videos = 0
        }
        usage = .from(bytes: bytes, videos: videos)
        hasLoaded = true
        clearedNotice = true
    }

    /// Native confirmation alert (spec 5.2): destructive first button 清除, second button 取消.
    static func runClearConfirmationAlert(title: String, informative: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = informative
        alert.addButton(withTitle: FL("清除"))
        alert.buttons.first?.hasDestructiveAction = true
        alert.addButton(withTitle: FL("取消"))
        return alert.runModal() == .alertFirstButtonReturn
    }
}

/// Settings › 网络 › 网络视频缓存 section (spec section 5).
struct RemoteCacheSettingsSection: View {
    @StateObject private var holder: FlayerLocal<RemoteCacheSettingsController>

    init(session: FlayerSession, environment: RemoteCacheSettingsEnvironment? = nil) {
        _holder = StateObject(wrappedValue: FlayerLocal(RemoteCacheSettingsController(
            model: environment == nil
                ? RemoteCacheSettingsModel(preferences: FlayerPreferencesStore.shared, cache: { [weak controller = session.controller] in controller?.remoteCache })
                : nil,
            environment: environment
        )))
    }

    private var controller: RemoteCacheSettingsController { holder.value }

    var body: some View {
        let display = controller.display
        Section(FL("网络视频缓存")) {
            Toggle(isOn: Binding(get: { controller.isEnabled }, set: { controller.isEnabled = $0 })) {
                Text(FL("缓存看过的网络视频"))
                Text(FL("把网盘和网址视频看过的部分存在这台 Mac 上，再次打开同一个文件时不必重新下载。"))
                    .settingsCaption()
                    .fixedSize(horizontal: false, vertical: true)
            }
            SettingsPickerRow(
                title: FL("缓存上限"),
                selection: Binding(get: { controller.capacityBytes }, set: { controller.capacityBytes = $0 }),
                items: display.capacityItems
            )
            .disabled(!display.isEnabled)
            LabeledContent {
                Text(display.usageText)
                    .monospacedDigit()
                    .foregroundStyle(FlayerPalette.textSecondary)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            } label: {
                VStack(alignment: .leading, spacing: FlayerSpace.gap) {
                    Text(FL("已使用"))
                    if let fraction = display.usageFraction {
                        FlayerProgressBar(fraction: fraction)
                            .frame(idealWidth: FlayerMetrics.remoteCacheBarMaxWidth, maxWidth: FlayerMetrics.remoteCacheBarMaxWidth)
                            .accessibilityHidden(true)
                    }
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(display.usageAccessibilityLabel)
            LabeledContent {
                SettingsButton(FL("清除缓存…")) {
                    Task { await controller.requestClear() }
                }
                .disabled(!display.canClear)
                .fixedSize()
            } label: {
                Text(FL("清除缓存"))
                Text(FL("关闭“记录播放历史与媒体库”时不写入缓存；清除播放历史也会清除缓存。"))
                    .settingsCaption()
                    .fixedSize(horizontal: false, vertical: true)
            }
            if display.clearedNotice {
                SettingsNote(text: FL("网络视频缓存已清除"))
            }
        }
        .task { await controller.refreshOnAppear() }
    }
}
