import AppKit
import Combine
import SwiftUI

extension FlayerMetrics {
    /// The height of the scrolling list of the stored episodes in the management form.
    static let offlineSheetListHeight: CGFloat = 320
}

// MARK: - Rules and data

/// One stored episode as the sheet lists it.
struct OfflineEpisodeRow: Equatable, Identifiable {
    var identity: OfflineEpisodeIdentity
    var name: String
    var bytes: Int
    var isPinned: Bool
    var isPlayable: Bool
    /// A write of this row is going on: its buttons are disabled and a mini spinner shows.
    var isBusy = false
    var error: String?

    var id: String { identity.source + "|" + identity.locator }
}

/// One series that has a policy.
struct OfflineSeriesRow: Equatable, Identifiable {
    var id: String
    var title: String
    var count: Int
    var includesCaptions: Bool
    var isBusy = false
    var error: String?
}

struct OfflineEpisodesSheetData: Equatable {
    enum Phase: Equatable {
        case loading
        case ready
        /// The service cannot be opened: the explanation under the title and a retry button.
        case unavailable(String)
    }

    var phase: Phase = .loading
    var skeletonVisible = false
    var usedBytes = 0
    var quotaBytes = 0
    var pinnedBytes = 0
    var freeBytes: Int?
    /// The series that is fetching now (its name), when a run is going on.
    var running: String?
    var series: [OfflineSeriesRow] = []
    var copies: [OfflineEpisodeRow] = []
    /// The delete confirmation is open for this row.
    var confirming: OfflineEpisodeRow?
}

enum OfflineEpisodesSheetRules {
    /// File sizes share the interface locale used in file properties, not the Mac's system language.
    static func bytes(_ count: Int) -> String {
        // Preserve the sheet's existing zero display rather than Foundation's "0 bytes".
        guard count > 0 else { return "0 KB" }
        return FlayerFileFacts.size(Int64(count))
    }

    static func usedLine(_ data: OfflineEpisodesSheetData) -> String {
        FL("已用 \(verbatim: bytes(data.usedBytes))，上限 \(verbatim: bytes(data.quotaBytes))")
    }

    static func pinnedLine(_ data: OfflineEpisodesSheetData) -> String {
        FL("其中固定 \(verbatim: bytes(data.pinnedBytes)) · 磁盘剩余 \(verbatim: data.freeBytes.map(bytes) ?? "—")")
    }

    static func fraction(_ data: OfflineEpisodesSheetData) -> Double {
        data.quotaBytes > 0 ? min(Double(data.usedBytes) / Double(data.quotaBytes), 1) : 0
    }

    /// The text of a series row's detail: "后面 N 集", with "含字幕" when the captions come along.
    static func seriesDetail(_ row: OfflineSeriesRow) -> String {
        let count = FL("后面 \(row.count) 集")
        return row.includesCaptions ? count + " · " + FL("含字幕") : count
    }

    /// The three states of the lists under the space block (spec 5.3).
    enum Lists: Equatable {
        /// Nothing stored and no policy: one empty state under the space block.
        case empty
        /// Everything: the sections that apply.
        case sections(showsSeries: Bool, showsCopies: Bool, seriesHint: Bool, copiesHint: Bool)
    }

    static func lists(_ data: OfflineEpisodesSheetData) -> Lists {
        if data.series.isEmpty, data.copies.isEmpty, data.running == nil { return .empty }
        return .sections(showsSeries: true, showsCopies: true, seriesHint: data.series.isEmpty, copiesHint: data.copies.isEmpty)
    }

    /// The height of the list box: its rows' height, at most `offlineSheetListHeight`; the full height until the rows have been measured.
    static func listHeight(content: CGFloat) -> CGFloat {
        content > 0 ? min(content, FlayerMetrics.offlineSheetListHeight) : FlayerMetrics.offlineSheetListHeight
    }

    // Each section makes one fit decision; a row with a longer label or a pin badge cannot be the only row to wrap.
    static func seriesInlineWidth(_ rows: [OfflineSeriesRow], scale: CGFloat) -> CGFloat {
        let nameFont = FlayerFit.nsFont(.rowLabel, scale: scale)
        let detailFont = FlayerFit.nsFont(.cardCaption, scale: scale)
        let buttonWidth = LibraryToolsRowFitting.compactPillWidth([FL("停止预取")], scale: scale)
        let busyWidth = rows.contains(where: \.isBusy) ? FlayerGlyph.md + FlayerSpace.sm : 0
        let labelsWidth = rows.map {
            FlayerFit.textWidth($0.title, font: nameFont) + FlayerSpace.md + FlayerFit.textWidth(seriesDetail($0), font: detailFont)
        }.max() ?? 0
        return labelsWidth + 2 * FlayerSpace.md + FlayerSpace.sm + buttonWidth + busyWidth
    }

    struct CopyColumns: Equatable {
        let play: CGFloat?
        let pin: CGFloat
        let delete: CGFloat
        let showsBusy: Bool

        var width: CGFloat {
            let widths: [CGFloat] = [showsBusy ? FlayerGlyph.md : nil, play, pin, delete].compactMap { $0 }
            return widths.reduce(0, +) + CGFloat(widths.count - 1) * FlayerSpace.sm
        }
    }

    static var pinTitles: [String] { [FL("固定"), FL("取消固定")] }

    static func copyColumns(_ rows: [OfflineEpisodeRow], scale: CGFloat) -> CopyColumns {
        CopyColumns(play: rows.contains(where: canPlay) ? LibraryToolsRowFitting.compactPillWidth([FL("播放")], scale: scale) : nil,
                    pin: LibraryToolsRowFitting.compactPillWidth(pinTitles, scale: scale),
                    delete: LibraryToolsRowFitting.compactPillWidth([FL("删除", context: "offline copy")], scale: scale),
                    showsBusy: rows.contains(where: \.isBusy))
    }

    static func copyInlineWidth(_ rows: [OfflineEpisodeRow], columns: CopyColumns, scale: CGFloat) -> CGFloat {
        let nameFont = FlayerFit.nsFont(.rowLabel, scale: scale)
        let sizeFont = FlayerFit.nsFont(.cardCaption, scale: scale)
        let labelsWidth = rows.map { row in
            let nameAndSize = FlayerFit.textWidth(row.name, font: nameFont) + FlayerSpace.sm
                + FlayerFit.textWidth(bytes(row.bytes), font: sizeFont)
            let badges = [row.isPinned ? FL("已固定") : nil, row.isPlayable ? nil : FL("已损坏")].compactMap { $0 }
            return nameAndSize + badges.reduce(0) { $0 + FlayerSpace.sm + LibraryToolsRowFitting.badgeWidth($1, scale: scale) }
        }.max() ?? 0
        return 4 * FlayerSpace.md + FlayerSpace.sm + labelsWidth + columns.width
    }
    /// Whether the "删除" button of a row works: not while pinned, not while a write of the row is going on.
    static func canDelete(_ row: OfflineEpisodeRow) -> Bool { !row.isPinned && !row.isBusy }

    /// The "播放" button is absent for a damaged copy.
    static func canPlay(_ row: OfflineEpisodeRow) -> Bool { row.isPlayable }

    /// The name of a copy: the label saved with the policy, else the title of the library row; both are joined. Unknown: the fallback text.
    static func name(label: String?, libraryTitle: String?) -> String {
        let label = label?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let title = libraryTitle?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        switch (label, title) {
        case let (label?, title?): return label == title ? label : label + " · " + title
        case let (label?, nil): return label
        case let (nil, title?): return title
        case (nil, nil): return FL("未记录名称的剧")
        }
    }

    /// The sheet's data from what the service said. `title` gives the library's title of a media ID.
    static func data(from snapshot: OfflineEpisodesController.Snapshot, title: (Int64) -> String?) -> OfflineEpisodesSheetData {
        var data = OfflineEpisodesSheetData(phase: .ready)
        let summary = snapshot.summary
        data.usedBytes = summary.usedBytes
        data.quotaBytes = summary.quotaBytes
        data.pinnedBytes = summary.pinnedBytes
        data.freeBytes = summary.volumeFreeBytes
        if let id = summary.activeSeriesID {
            let label = snapshot.series.first { $0.id == id }?.displayTitle
            data.running = label ?? FL("未记录名称的剧")
        }
        data.series = snapshot.series.map {
            OfflineSeriesRow(id: $0.id, title: name(label: $0.displayTitle, libraryTitle: nil), count: $0.policy.nextCount,
                             includesCaptions: $0.policy.includeSelectedCaptions)
        }
        data.copies = snapshot.inventory.map {
            OfflineEpisodeRow(identity: $0.identity, name: name(label: $0.displayTitle, libraryTitle: title($0.identity.mediaID)),
                              bytes: $0.bytes, isPinned: $0.isPinned, isPlayable: $0.isPlayable)
        }
        return data
    }

    /// The explanation of a store that cannot be opened.
    static func unavailableMessage(_ error: Error) -> String {
        if let known = error as? OfflineEpisodeError {
            if known == .busy { return FL("另一个 Flayer 正在使用离线剧集。请关闭它后重试。") }
            return known.errorDescription ?? error.localizedDescription
        }
        return error.localizedDescription
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

// MARK: - Model

/// What the sheet needs from the service. Tests pass fakes; the live sheet passes the controller.
struct OfflineEpisodesBackend {
    var load: () async throws -> OfflineEpisodesSheetData
    var stopRunning: () -> Void
    var disablePrefetch: (String) async throws -> Void
    var setPinned: (Bool, OfflineEpisodeIdentity) async throws -> Void
    var remove: (OfflineEpisodeIdentity) async throws -> Void
    /// Starts playing the stored copy.
    var play: (OfflineEpisodeIdentity) async throws -> Void
    var sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
}

extension OfflineEpisodesBackend {
    /// A backend that reads and writes nothing.
    static let inert = OfflineEpisodesBackend(
        load: { OfflineEpisodesSheetData() }, stopRunning: {}, disablePrefetch: { _ in }, setPinned: { _, _ in }, remove: { _ in }, play: { _ in })
}

@MainActor
final class OfflineEpisodesSheetModel: ObservableObject {
    @Published private(set) var data = OfflineEpisodesSheetData()
    private let backend: OfflineEpisodesBackend
    private let finish: () -> Void
    private var skeleton: Task<Void, Never>?
    private var loadGeneration = 0
    private var busySeries = Set<String>()
    private var busyCopies = Set<String>()

    init(backend: OfflineEpisodesBackend, finish: @escaping () -> Void = {}) {
        self.backend = backend
        self.finish = finish
    }

    /// A model that shows `data` and does nothing (render pictures and tests that look only at the page).
    init(fixture data: OfflineEpisodesSheetData) {
        self.data = data
        self.backend = .inert
        self.finish = {}
    }

    deinit { skeleton?.cancel() }

    /// Reads everything. The first read shows the skeleton only when it takes more than 0.6 seconds.
    func load(quiet: Bool = false) async {
        loadGeneration += 1
        let generation = loadGeneration
        if !quiet {
            data.phase = .loading
            skeleton?.cancel()
            skeleton = Task { [weak self] in
                guard let self else { return }
                do { try await self.backend.sleep(OfflinePrefetchPopoverRules.skeletonDelay) } catch { return }
                if self.loadGeneration == generation, self.data.phase == .loading { self.data.skeletonVisible = true }
            }
        }
        do {
            var fresh = try await backend.load()
            guard loadGeneration == generation else { return }
            // What is half done stays: a row's error, in-flight busy state, and open confirmation survive a re-read.
            fresh.confirming = data.confirming.flatMap { open in fresh.copies.first { $0.id == open.id } }
            for index in fresh.series.indices {
                let id = fresh.series[index].id
                fresh.series[index].isBusy = busySeries.contains(id)
                fresh.series[index].error = data.series.first { $0.id == id }?.error
            }
            for index in fresh.copies.indices {
                let id = fresh.copies[index].id
                fresh.copies[index].isBusy = busyCopies.contains(id)
                fresh.copies[index].error = data.copies.first { $0.id == id }?.error
            }
            skeleton?.cancel()
            fresh.skeletonVisible = false
            data = fresh
        } catch {
            guard loadGeneration == generation else { return }
            skeleton?.cancel()
            data = OfflineEpisodesSheetData(phase: .unavailable(OfflineEpisodesSheetRules.unavailableMessage(error)))
        }
    }

    func retry() async { await load() }

    func stopRunning() { backend.stopRunning() }

    func stopPrefetch(_ id: String) async {
        guard !busySeries.contains(id), let row = data.series.first(where: { $0.id == id }), !row.isBusy else { return }
        busySeries.insert(id)
        mark(series: id, busy: true, error: nil)
        do {
            try await backend.disablePrefetch(id)
        } catch {
            busySeries.remove(id)
            mark(series: id, busy: false, error: Self.message(error))
            return
        }
        busySeries.remove(id)
        await load(quiet: true)
    }

    func togglePin(_ id: String) async {
        guard !busyCopies.contains(id), let row = data.copies.first(where: { $0.id == id }), !row.isBusy else { return }
        busyCopies.insert(id)
        mark(copy: id, busy: true, error: nil)
        do {
            try await backend.setPinned(!row.isPinned, row.identity)
        } catch {
            busyCopies.remove(id)
            mark(copy: id, busy: false, error: Self.message(error))
            return
        }
        busyCopies.remove(id)
        await load(quiet: true)
    }

    /// 删除: opens the confirmation page (nothing is deleted yet).
    func askDelete(_ id: String) {
        guard !busyCopies.contains(id), let row = data.copies.first(where: { $0.id == id }), OfflineEpisodesSheetRules.canDelete(row) else { return }
        data.confirming = row
    }

    func cancelDelete() { data.confirming = nil }

    func confirmDelete() async {
        guard let row = data.confirming, !busyCopies.contains(row.id) else { return }
        data.confirming = nil
        busyCopies.insert(row.id)
        mark(copy: row.id, busy: true, error: nil)
        do {
            try await backend.remove(row.identity)
        } catch {
            busyCopies.remove(row.id)
            mark(copy: row.id, busy: false, error: Self.message(error))
            return
        }
        busyCopies.remove(row.id)
        await load(quiet: true)
    }

    func play(_ id: String) async {
        guard !busyCopies.contains(id), let row = data.copies.first(where: { $0.id == id }), OfflineEpisodesSheetRules.canPlay(row), !row.isBusy else { return }
        busyCopies.insert(id)
        mark(copy: id, busy: true, error: nil)
        do {
            try await backend.play(row.identity)
        } catch {
            busyCopies.remove(id)
            mark(copy: id, busy: false, error: Self.message(error))
            return
        }
        busyCopies.remove(id)
        mark(copy: id, busy: false, error: nil)
        finish()
    }

    private func mark(copy id: String, busy: Bool, error: String?) {
        guard let index = data.copies.firstIndex(where: { $0.id == id }) else { return }
        data.copies[index].isBusy = busy
        data.copies[index].error = error
    }

    private func mark(series id: String, busy: Bool, error: String?) {
        guard let index = data.series.firstIndex(where: { $0.id == id }) else { return }
        data.series[index].isBusy = busy
        data.series[index].error = error
    }

    private static func message(_ error: Error) -> String { (error as? LocalizedError)?.errorDescription ?? error.localizedDescription }
}

// MARK: - Views

/// The management form of the stored episodes: the space, the series that fetch, the stored episodes.
struct OfflineEpisodesSheetBody: View {
    @ObservedObject var model: OfflineEpisodesSheetModel
    let close: () -> Void
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerTextScale) private var scale
    /// The height of the stored-episodes list as laid out: the box is as tall as its rows, up to `offlineSheetListHeight`.
    @StateObject private var listContentHeight = FlayerLocal<CGFloat>(0)

    private var data: OfflineEpisodesSheetData { model.data }

    var body: some View {
        Group {
            if let row = data.confirming { confirmPage(row) } else { listPage }
        }
        .animation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion), value: data.confirming?.id)
    }

    // MARK: List page

    private var listPage: some View {
        SheetFrame(symbol: "arrow.down.circle", title: FL("管理离线剧集"),
                   message: FL("离线剧集是从你允许的 WebDAV 服务器上完整存到本机的文件，只给 Flayer 播放用。")) {
            switch data.phase {
            case .loading: skeleton
            case .unavailable(let message): unavailable(message)
            case .ready: ready
            }
        } buttons: {
            Spacer()
            FlayerPillButton(title: FL("完成"), style: .prominent, isDefault: true, isCancel: true, action: close)
        }
    }

    private var skeleton: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.lg) {
            ForEach(0..<3, id: \.self) { _ in
                VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                    ForEach(0..<2, id: \.self) { index in
                        RoundedRectangle(cornerRadius: FlayerRadius.xs, style: .continuous).fill(FlayerPalette.quietFill)
                            .frame(height: 14).frame(maxWidth: index == 1 ? 240 : .infinity, alignment: .leading)
                    }
                }
            }
        }
        .opacity(data.skeletonVisible ? 1 : 0)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityHidden(true)
    }

    private func unavailable(_ message: String) -> some View {
        FlayerEmptyState(symbol: "exclamationmark.triangle", title: FL("无法打开离线剧集"), message: message, actionTitle: FL("重试"),
                         action: { Task { await model.retry() } }, scale: .small)
            .frame(maxWidth: .infinity)
    }

    private var ready: some View {
        // The section headers carry their own space above and below, so the sections are not spaced again here.
        VStack(alignment: .leading, spacing: 0) {
            spaceBlock.padding(.bottom, FlayerSpace.md)
            switch OfflineEpisodesSheetRules.lists(data) {
            case .empty:
                FlayerEmptyState(symbol: "arrow.down.circle", title: FL("还没有离线剧集"),
                                 message: FL("打开离线预取的剧在播放时，会把后面几集完整存到本机。"), scale: .small)
                    .frame(maxWidth: .infinity)
            case .sections(_, _, let seriesHint, let copiesHint):
                if let running = data.running { runningBlock(running) }
                FlayerSectionHeader(title: FL("预取的剧"))
                if seriesHint {
                    hint(FL("还没有开启离线预取的剧。在剧集详情页的“更多”菜单里选“离线预取…”。"))
                } else {
                    seriesRows
                }
                FlayerSectionHeader(title: FL("离线剧集"))
                if copiesHint {
                    hint(FL("还没有存到本机的集。"))
                } else {
                    copyCard(measuredHeight: listContentHeight, scale: scale)
                }
            }
        }
    }

    private func hint(_ text: String) -> some View {
        Text(text).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary).fixedSize(horizontal: false, vertical: true)
    }

    private var spaceBlock: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.xs) {
            FlayerSectionHeader(title: FL("空间"))
            Text(OfflineEpisodesSheetRules.usedLine(data)).flayerFont(.rowLabel).foregroundStyle(FlayerPalette.textPrimary)
            FlayerProgressBar(fraction: OfflineEpisodesSheetRules.fraction(data)).accessibilityLabel(FL("已用空间"))
            Text(OfflineEpisodesSheetRules.pinnedLine(data)).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
            Text(FL("空间不够时，Flayer 先删去最久没看、没有固定的离线剧集。")).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func runningBlock(_ name: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            FlayerSectionHeader(title: FL("正在预取"))
            HStack(spacing: FlayerSpace.md) {
                Text(verbatim: name).flayerFont(.rowLabel).foregroundStyle(FlayerPalette.textPrimary).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: FlayerSpace.sm)
                FlayerPillButton(title: FL("停止"), style: .secondary, size: .compact, action: model.stopRunning)
            }
            .frame(minHeight: 34)
        }
    }

    // MARK: Rows

    private var seriesRows: some View {
        let reserveBusy = data.series.contains(where: \.isBusy)
        return ViewThatFits(in: .horizontal) {
            LibraryToolsInlineList(requiredWidth: OfflineEpisodesSheetRules.seriesInlineWidth(data.series, scale: scale)) {
                seriesRows(inline: true, reserveBusy: reserveBusy)
            }
            stackedSeriesRows
        }
    }

    var stackedSeriesRows: some View {
        seriesRows(inline: false, reserveBusy: false)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func seriesRows(inline: Bool, reserveBusy: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(data.series) { seriesRow($0, inline: inline, reserveBusy: reserveBusy) }
        }
    }

    private func seriesRow(_ row: OfflineSeriesRow, inline: Bool, reserveBusy: Bool) -> some View {
        VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
            if inline {
                HStack(spacing: FlayerSpace.md) {
                    seriesLabel(row)
                    Spacer(minLength: FlayerSpace.sm)
                    stopButton(row, reserveBusy: reserveBusy)
                }
            } else {
                VStack(alignment: .leading, spacing: FlayerSpace.xs) {
                    seriesLabel(row)
                    stopButton(row, reserveBusy: false)
                }
            }
            if let error = row.error { FlayerFormMessage(text: error) }
        }
        .frame(minHeight: 34)
        .accessibilityElement(children: .contain)
    }

    private func seriesLabel(_ row: OfflineSeriesRow) -> some View {
        HStack(spacing: FlayerSpace.md) {
            Text(verbatim: row.title).flayerFont(.rowLabel).foregroundStyle(FlayerPalette.textPrimary).lineLimit(1).truncationMode(.tail)
            Text(OfflineEpisodesSheetRules.seriesDetail(row)).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1)
        }
    }

    private func stopButton(_ row: OfflineSeriesRow, reserveBusy: Bool) -> some View {
        HStack(spacing: FlayerSpace.sm) {
            busyIndicator(active: row.isBusy, reserved: reserveBusy)
            FlayerPillButton(title: FL("停止预取"), style: .secondary, size: .compact, isEnabled: !row.isBusy) { Task { await model.stopPrefetch(row.id) } }
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    /// The fill belongs to the whole viewport, even when the wrapped rows prefer less width.
    func copyCard(measuredHeight: FlayerLocal<CGFloat>, scale: CGFloat) -> some View {
        let columns = OfflineEpisodesSheetRules.copyColumns(data.copies, scale: scale)
        let required = OfflineEpisodesSheetRules.copyInlineWidth(data.copies, columns: columns, scale: scale)
        return FlayerScrollView {
            ViewThatFits(in: .horizontal) {
                LibraryToolsInlineList(requiredWidth: required) { copyRows(columns: columns) }
                stackedCopyRows
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measuredHeight.value = $0 }
        }
        .frame(height: OfflineEpisodesSheetRules.listHeight(content: measuredHeight.value))
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: FlayerRadius.control, style: .continuous).fill(FlayerPalette.quietFill))
    }

    var stackedCopyRows: some View {
        copyRows(columns: nil)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func copyRows(columns: OfflineEpisodesSheetRules.CopyColumns?) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(data.copies) { copyRow($0, columns: columns) }
        }
    }

    private func copyRow(_ row: OfflineEpisodeRow, columns: OfflineEpisodesSheetRules.CopyColumns?) -> some View {
        VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
            if let columns {
                HStack(spacing: FlayerSpace.md) {
                    copyLabel(row)
                    Spacer(minLength: FlayerSpace.sm)
                    copyButtons(row, columns: columns)
                }
            } else {
                VStack(alignment: .leading, spacing: FlayerSpace.xs) {
                    copyLabel(row)
                    copyButtons(row, columns: nil)
                }
            }
            if let error = row.error { FlayerFormMessage(text: error) }
        }
        .padding(.horizontal, FlayerSpace.md)
        .padding(.vertical, FlayerSpace.xs)
        .frame(minHeight: 34)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(row.name + FL("，") + OfflineEpisodesSheetRules.bytes(row.bytes))
        .accessibilityValue([row.isPinned ? FL("已固定") : nil, row.isPlayable ? nil : FL("已损坏")].compactMap { $0 }.joined(separator: FL("，")))
    }

    private func copyLabel(_ row: OfflineEpisodeRow) -> some View {
        HStack(spacing: FlayerSpace.sm) {
            Text(verbatim: row.name).flayerFont(.rowLabel).foregroundStyle(FlayerPalette.textPrimary).lineLimit(1).truncationMode(.middle)
            Text(OfflineEpisodesSheetRules.bytes(row.bytes)).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1)
            if row.isPinned { FlayerBadge(text: FL("已固定"), tone: .neutral) }
            if !row.isPlayable { FlayerBadge(text: FL("已损坏"), tone: .warning) }
        }
    }

    private func copyButtons(_ row: OfflineEpisodeRow, columns: OfflineEpisodesSheetRules.CopyColumns?) -> some View {
        HStack(spacing: FlayerSpace.sm) {
            busyIndicator(active: row.isBusy, reserved: columns?.showsBusy == true)
            if OfflineEpisodesSheetRules.canPlay(row) {
                FlayerPillButton(title: FL("播放"), style: .secondary, size: .compact, isEnabled: !row.isBusy,
                                 minWidth: columns?.play) { Task { await model.play(row.id) } }
            } else if let width = columns?.play {
                // A damaged copy has no Play control. The empty slot keeps the following columns aligned.
                Color.clear.frame(width: width, height: 0).accessibilityHidden(true).allowsHitTesting(false)
            }
            FlayerPillButton(title: row.isPinned ? FL("取消固定") : FL("固定"), style: .secondary, size: .compact,
                             isEnabled: !row.isBusy, reservedTitles: columns == nil ? [] : OfflineEpisodesSheetRules.pinTitles,
                             minWidth: columns?.pin) { Task { await model.togglePin(row.id) } }
            FlayerPillButton(title: FL("删除", context: "offline copy"), style: .destructive, size: .compact,
                             isEnabled: OfflineEpisodesSheetRules.canDelete(row), minWidth: columns?.delete) { model.askDelete(row.id) }
                .help(row.isPinned ? FL("先取消固定才能删除") : "")
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder private func busyIndicator(active: Bool, reserved: Bool) -> some View {
        if active {
            ProgressView().controlSize(.mini).frame(width: reserved ? FlayerGlyph.md : nil)
        } else if reserved {
            Color.clear.frame(width: FlayerGlyph.md, height: 0).accessibilityHidden(true).allowsHitTesting(false)
        }
    }

    // MARK: Delete confirmation

    private func confirmPage(_ row: OfflineEpisodeRow) -> some View {
        FlayerDialogFrame(title: FL("删除“\(verbatim: row.name)”的离线副本？"), symbol: "archivebox",
                          message: FL("只删除存在本机的这一份，服务器上的文件不受影响。"), confirmTitle: FL("删除", context: "offline copy"),
                          isDestructive: true, onCancel: { model.cancelDelete() }, onConfirm: { Task { await model.confirmDelete() } }) { EmptyView() }
    }
}

/// The layout of the form: the icon block, the title and message, the content and the row of buttons (`FlayerDialogFrame` has only two).
private struct SheetFrame<Content: View, Buttons: View>: View {
    let symbol: String
    var tint: Color = FlayerPalette.accent
    let title: String
    let message: String?
    let content: Content
    let buttons: Buttons

    init(symbol: String, tint: Color = FlayerPalette.accent, title: String, message: String? = nil,
         @ViewBuilder content: () -> Content, @ViewBuilder buttons: () -> Buttons) {
        self.symbol = symbol
        self.tint = tint
        self.title = title
        self.message = message
        self.content = content()
        self.buttons = buttons()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.lg) {
            HStack(alignment: message == nil ? .center : .top, spacing: FlayerSpace.md) {
                Image(systemName: symbol)
                    .font(.flayerGlyph(FlayerMetrics.dialogIconGlyph, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: FlayerMetrics.actionIconTile, height: FlayerMetrics.actionIconTile)
                    .background(RoundedRectangle(cornerRadius: FlayerRadius.iconTile, style: .continuous).fill(FlayerPalette.selectedFill))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                    FlayerShortText(text: title, style: .sectionTitle)
                        .foregroundStyle(FlayerPalette.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                    if let message { FlayerDialogMessage(text: message) }
                }
                Spacer(minLength: 0)
            }
            content
            HStack(spacing: FlayerSpace.sm) { buttons }
        }
        .padding(FlayerSpace.xl)
    }
}

// MARK: - Live and presenting

/// The form over a session: the controller's service behind the model.
@MainActor struct OfflineEpisodesSheet: View {
    let session: FlayerSession
    let close: () -> Void
    @StateObject private var model: OfflineEpisodesSheetModel

    init(session: FlayerSession, close: @escaping () -> Void) {
        self.session = session
        self.close = close
        let controller = session.offline
        let library = session.controller.library
        _model = StateObject(wrappedValue: OfflineEpisodesSheetModel(backend: OfflineEpisodesBackend(
            load: { @MainActor in
                let snapshot = try await controller.snapshot()
                return OfflineEpisodesSheetRules.data(from: snapshot, title: { library.item(id: $0)?.title })
            },
            stopRunning: { @MainActor in controller.stop() },
            disablePrefetch: { @MainActor in try await controller.service().disablePrefetch(id: $0) },
            setPinned: { @MainActor pinned, identity in try await controller.service().setPinned(pinned, identity: identity) },
            remove: { @MainActor in try await controller.service().remove($0) },
            play: { @MainActor [weak session] identity in
                guard let session else { return }
                try await session.openOfflineEpisode(identity, using: try controller.service(), autoplay: true)
                session.window?.makeKeyAndOrderFront(nil)
                session.ui.showOSD(FL("正在播放存在本机的副本"), symbol: "arrow.down.circle")
            }), finish: close))
    }

    @StateObject private var hasLoaded = FlayerLocal(false)

    var body: some View {
        let revision = session.offline.revision
        OfflineEpisodesSheetBody(model: model, close: close)
            .task(id: revision) {
                let quiet = hasLoaded.value
                hasLoaded.value = true
                await model.load(quiet: quiet)
            }
    }

    /// The space the offline episodes use and how many there are; nil when they cannot be read. Builds the service only when its folder exists.
    @MainActor static func summary(session: FlayerSession) async -> (usedBytes: Int, episodeCount: Int)? {
        guard (session.attachedPreferences ?? .shared).value.allowsLocal(.offlinePrefetch) else { return nil }
        let controller = session.offline
        guard controller.hasService || controller.cacheFolderExists else { return (0, 0) }
        guard let snapshot = try? await controller.snapshot() else { return nil }
        return (snapshot.summary.usedBytes, snapshot.summary.episodeCount)
    }

    private struct Open {
        let session: ObjectIdentifier
        let close: () -> Void
    }

    @MainActor private static var current: Open?

    /// Opens the form over `window` (the settings window, or the player window from the popover). Nothing happens while offline prefetch is off.
    @MainActor static func present(session: FlayerSession, window: NSWindow?) {
        guard mayPresent(session: session) else { return }
        Task { @MainActor in
            let _: Void? = await FlayerDialog.run(window: window ?? session.window, width: FlayerMetrics.dialogWideWidth) { finish in
                current = Open(session: ObjectIdentifier(session), close: { finish(nil) })
                return OfflineEpisodesSheet(session: session, close: { finish(nil) })
            }
            current = nil
        }
    }

    /// Whether the form may open now: offline prefetch is on (with the master switch above it) and the form is not open already.
    @MainActor static func mayPresent(session: FlayerSession) -> Bool {
        (session.attachedPreferences ?? .shared).value.allowsLocal(.offlinePrefetch) && current == nil
    }

    /// Ends the sheet if it is open (offline prefetch was switched off).
    @MainActor static func dismissIfOpen(session: FlayerSession) {
        guard let open = current, open.session == ObjectIdentifier(session) else { return }
        open.close()
    }
}

// MARK: - Fixture

/// The states of the render surfaces and the tests: data only.
enum OfflineEpisodesSheetFixture {
    private static func identity(_ n: Int) -> OfflineEpisodeIdentity { .init(source: "fixture-source", locator: "fixture-\(n)", mediaID: Int64(n)) }

    static func copy(_ n: Int, name: String, bytes: Int, pinned: Bool = false, playable: Bool = true) -> OfflineEpisodeRow {
        OfflineEpisodeRow(identity: identity(n), name: name, bytes: bytes, isPinned: pinned, isPlayable: playable)
    }

    static func series(_ id: String, _ title: String, count: Int, captions: Bool = false) -> OfflineSeriesRow {
        OfflineSeriesRow(id: id, title: title, count: count, includesCaptions: captions)
    }

    private static let gigabyte = 1_000_000_000

    static func full() -> OfflineEpisodesSheetData {
        var data = OfflineEpisodesSheetData(phase: .ready)
        data.usedBytes = 6_200_000_000; data.quotaBytes = 20 * gigabyte; data.pinnedBytes = 1_400_000_000; data.freeBytes = 212 * gigabyte
        data.running = "星环战记" // l10n-ignore
        data.series = [series("a", "晴空物语", count: 2, captions: true), series("b", "星环战记", count: 3)] // l10n-ignore
        data.copies = [copy(4, name: "晴空物语 第4集", bytes: 1_100_000_000, pinned: true), // l10n-ignore
                       copy(5, name: "晴空物语 第5集", bytes: 1_200_000_000), // l10n-ignore
                       copy(2, name: "星环战记 第2集", bytes: 900_000_000, playable: false)] // l10n-ignore
        return data
    }

    static func empty() -> OfflineEpisodesSheetData {
        var data = OfflineEpisodesSheetData(phase: .ready)
        data.quotaBytes = 20 * gigabyte; data.freeBytes = 212 * gigabyte
        return data
    }

    static func confirming() -> OfflineEpisodesSheetData {
        var data = full()
        data.confirming = data.copies[1]
        return data
    }

    static func unavailable() -> OfflineEpisodesSheetData {
        OfflineEpisodesSheetData(phase: .unavailable(OfflineEpisodesSheetRules.unavailableMessage(OfflineEpisodeError.busy)))
    }
}
