import Foundation

// The pure rules of the drive browser's page (drive-browser spec 1, 2.1, 2.2, 2.6, 2.7): which host, which listing phase,
// which source cards, which summary and footnote text, how the list is ordered and filtered. No views, no clocks, no I/O,
// so that every rule can be tested.

/// Where the browser is drawn: a page of the home column (no media open) or the panel over the video (media open).
enum DriveBrowserHost: Equatable, Sendable {
    case page, overlay

    /// The host the entry points open: the page while nothing plays, the panel over the video otherwise (spec 1.2).
    static func forEntryPoint(hasMedia: Bool) -> DriveBrowserHost { hasMedia ? .overlay : .page }
}

/// What the folder area shows while a listing runs (spec 2.6). The timing is the model's (an injected sleeper), not the view's.
enum DriveListingPhase: Equatable, Sendable {
    /// Nothing is loading.
    case idle
    /// The first 600 ms: the header only, with the summary line "正在列出…" and a small spinner (no flash of skeleton).
    case quiet
    /// After 600 ms: eight skeleton tiles or rows.
    case skeleton
    /// After 10 s: the skeleton and the notice "网盘响应较慢，仍在等待…" with 取消.
    case slow

    static let skeletonDelay: Duration = .milliseconds(600)
    /// The time after `skeletonDelay` at which the slow notice appears (10 s from the start).
    static let slowDelay: Duration = .milliseconds(9_400)

    var showsSkeleton: Bool { self == .skeleton || self == .slow }
}

// MARK: - Sources (root level)

/// One card of the root page.
struct DriveSourceItem: Identifiable, Equatable {
    enum Kind: Equatable { case drive, share, volume, server }
    enum Status: Equatable {
        case browsable
        /// The drive is starting up (e.g. launching its local helper).
        case starting
        /// The first sentence of the provider's message.
        case attention(String)
        /// A saved SMB share that is not mounted.
        case needsConnect
    }

    let id: String
    var kind: Kind
    var title: String
    var status: Status
    var place: NASBrowserState.Place

    var symbol: String {
        switch kind {
        case .drive: return "externaldrive.badge.icloud"
        case .share: return "server.rack"
        case .volume: return "externaldrive.connected.to.line.below"
        case .server: return "play.tv"
        }
    }
}

/// A group of the root page; empty groups are not drawn.
struct DriveSourceGroup: Identifiable, Equatable {
    enum Kind: Equatable, CaseIterable { case drives, shares, volumes, servers }
    let kind: Kind
    var items: [DriveSourceItem]
    var id: Kind { kind }
}

enum DriveSourceCatalog {
    /// Groups in the spec's order: 网盘, SMB 共享, 已挂载网络卷, Jellyfin · Emby. Empty groups are left out.
    static func groups(driveRows: [NASBrowserState.DriveRow], shares: [FlayerSMBShare], mountedShares: Set<UUID>, volumes: [URL],
                       servers: [MediaServerAccount]) -> [DriveSourceGroup] {
        let drives = driveRows.map { row -> DriveSourceItem in
            let status: DriveSourceItem.Status
            switch row.availability {
            case .ready, .hidden: status = row.isStarting ? .starting : .browsable
            case .needsAttention(let issue): status = .attention(firstSentence(issue.message))
            }
            return DriveSourceItem(id: "drive:" + row.id, kind: .drive, title: FlayerDisplayText.displayName(row.title), status: status, place: .drive(row.id))
        }
        let shareItems = shares.map {
            DriveSourceItem(id: "share:" + $0.id.uuidString, kind: .share, title: FlayerDisplayText.displayName($0.name),
                            status: mountedShares.contains($0.id) ? .browsable : .needsConnect, place: .share($0.id))
        }
        let volumeItems = volumes.map {
            DriveSourceItem(id: "volume:" + $0.path, kind: .volume, title: FlayerDisplayText.displayName($0.lastPathComponent), status: .browsable, place: .volume($0))
        }
        let serverItems = servers.map {
            DriveSourceItem(id: "server:" + $0.id.uuidString, kind: .server, title: FlayerDisplayText.displayName($0.name), status: .browsable, place: .server($0.id))
        }
        let all: [DriveSourceGroup] = [
            DriveSourceGroup(kind: .drives, items: drives), DriveSourceGroup(kind: .shares, items: shareItems),
            DriveSourceGroup(kind: .volumes, items: volumeItems), DriveSourceGroup(kind: .servers, items: serverItems),
        ]
        return all.filter { !$0.items.isEmpty }
    }

    /// The first sentence of a provider's message (up to the first sentence end, kept with it).
    static func firstSentence(_ message: String) -> String {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        var result = ""
        let characters = Array(trimmed)
        for (index, character) in characters.enumerated() {
            result.append(character)
            // l10n-ignore
            if "。！？".contains(character) { break }
            // ASCII marks end a sentence only before a space or at the end ("1.1.2" is a version, not a sentence).
            if ".!?".contains(character), index + 1 == characters.count || characters[index + 1].isWhitespace { break }
        }
        return result
    }
}

// MARK: - Breadcrumb

enum DriveCrumbs {
    struct Item: Equatable {
        /// Nil for the ellipsis of a compact breadcrumb.
        var title: String?
        /// The level a click goes to: -1 is the root, 0... index into the state's path; nil is not clickable.
        var level: Int?
        var isCurrent = false
    }

    /// `NAS 与媒体库 › source › folder ...`; compact (under 760 pt) shows `… › parent › current`. `formTitle` replaces the path (a form level).
    static func items(rootTitle: String, path: [String], formTitle: String? = nil, compact: Bool) -> [Item] {
        var all = [Item(title: FlayerDisplayText.displayName(rootTitle), level: -1)]
        if let formTitle {
            all.append(Item(title: FlayerDisplayText.displayName(formTitle), level: nil, isCurrent: true))
        } else {
            for (index, title) in path.enumerated() {
                all.append(Item(title: FlayerDisplayText.displayName(title), level: index, isCurrent: index == path.count - 1))
            }
        }
        if all.count == 1 { all[0].isCurrent = true }
        guard compact, all.count > 3 else { return all }
        return [Item(title: nil, level: nil)] + all.suffix(2)
    }

    /// A level as it stands in the line. An item without a title is the `…` for the levels in `hidden`.
    struct Fitted: Equatable {
        var item: Item
        var width: CGFloat
        var hidden: [Item] = []
        /// The name is longer than its place.
        var isShortened = false
    }

    /// What is left of a shortened level at least: the folder above, and the one that is open.
    static let leastParent: CGFloat = 72
    static let leastCurrent: CGFloat = 96

    /// The levels that stand in a line of `width`, in this order of giving way: all of them; the middle folded from the left; the root folded as
    /// well; the folder above shortened, then the open one; at last only `… › current`. The open folder is always the last. Pure.
    /// `separator`: the sign between two levels with the space around it. `fold`: the width of `…`.
    static func fit(_ items: [Item], width: CGFloat, separator: CGFloat = 0, fold: CGFloat, measure: (String) -> CGFloat) -> [Fitted] {
        guard let last = items.last else { return [] }
        let all = items.map { Fitted(item: $0, width: measure($0.title ?? "")) }
        func folded(_ hidden: ArraySlice<Item>) -> Fitted { Fitted(item: Item(title: nil, level: nil), width: fold, hidden: Array(hidden)) }
        func total(_ line: [Fitted]) -> CGFloat { line.reduce(0) { $0 + $1.width } + separator * CGFloat(line.count - 1) }
        func shortened(_ part: Fitted, to width: CGFloat) -> Fitted {
            guard width < part.width else { return part }
            var part = part
            part.width = max(width, 0)
            part.isShortened = true
            return part
        }

        if total(all) <= width { return all }
        guard items.count > 1 else { return [shortened(all[0], to: width)] }
        if items.count > 3 {
            for first in 2...(items.count - 2) {
                let line = [all[0], folded(items[1..<first])] + all[first...]
                if total(line) <= width { return line }
            }
        }
        // `… › parent › current`; a path of two levels has nothing to fold.
        let head = items.count > 2 ? [folded(items.dropLast(2))] : [], parent = all[all.count - 2], current = all[all.count - 1]
        if total(head + [parent, current]) <= width { return head + [parent, current] }
        let room = width - total(head + [Fitted(item: last, width: 0), Fitted(item: last, width: 0)])
        let left = max(min(parent.width, leastParent), min(parent.width, room - current.width))
        if room - left >= min(current.width, leastCurrent) { return head + [shortened(parent, to: left), shortened(current, to: room - left)] }
        return [folded(items.dropLast()), shortened(current, to: width - fold - separator)]
    }
}

// MARK: - Summary line and footnote

struct DriveFolderSummary: Equatable {
    var videos = 0
    var watched = 0
    var inProgress = 0
    var folders = 0

    /// Counts the listed (filtered) entries; a state is looked up by the entry's library path.
    static func make(entries: [NetworkShareEntry], phase: (NetworkShareEntry) -> DriveWatchState.Phase?) -> DriveFolderSummary {
        var summary = DriveFolderSummary()
        for entry in entries {
            switch entry.kind {
            case .folder: summary.folders += 1
            case .media:
                summary.videos += 1
                switch phase(entry) {
                case .watched?: summary.watched += 1
                case .inProgress?: summary.inProgress += 1
                default: break
                }
            case .subtitle: break
            }
        }
        return summary
    }

    /// `24 个视频 · 已看 3 个 · 1 个看到一半`; parts with 0 are left out; an all-folder listing says only the folder count.
    var text: String? {
        var parts: [String] = []
        if videos > 0 {
            parts.append(videos == 1 ? FL("1 个视频") : FL("\(videos) 个视频"))
            if watched > 0 { parts.append(FL("已看 \(watched) 个")) }
            if inProgress > 0 { parts.append(FL("\(inProgress) 个看到一半")) }
        }
        if folders > 0 {
            let part = folders == 1 ? FL("1 个文件夹") : FL("\(folders) 个文件夹")
            if parts.isEmpty, let first = part.first, first.isLowercase {
                parts.append(String(first).uppercased(with: FlayerL10n.locale) + part.dropFirst())
            } else {
                parts.append(part)
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

enum DriveFootnote {
    /// The line at the bottom of the scroll content (spec 2.7): the provider's note, then the picture reading figures.
    static func text(provider: String?, status: DrivePictureSessionStatus, showsDone: Bool, driveID: String? = nil) -> String? {
        var parts: [String] = []
        if let provider, !provider.isEmpty { parts.append(provider) }
        if status.pausedForNetworkPlayback {
            parts.append(FL("播放网络视频时暂停读取画面"))
        } else if status.isPausedForSlowDrive(driveID) {
            parts.append(FL("网盘响应很慢，稍后继续读取画面"))
        } else if status.isReading {
            parts.append(FL("正在读取画面 \(status.driveReadsFinished)/\(status.driveReadsTotal) · 本次已读取 \(bytes(status.bytesRead))"))
        } else if showsDone, status.driveReadsTotal > 0 {
            if let summary = failureSummary(status.readFailures) {
                parts.append(FL("画面读取结束 \(status.driveReadsFinished)/\(status.driveReadsTotal) · 本次读取 \(bytes(status.bytesRead))"))
                parts.append(summary)
            } else {
                parts.append(FL("已读取 \(status.driveReadsTotal) 个画面，共 \(bytes(status.bytesRead))"))
            }
        } else if showsDone, let summary = failureSummary(status.readFailures) {
            parts.append(summary)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func failureSummary(_ failures: DrivePictureFailureCounts) -> String? {
        guard failures.total > 0 else { return nil }
        var reasons: [String] = []
        if failures.timedOut > 0 { reasons.append(FL("\(failures.timedOut) 个超时")) }
        if failures.noData > 0 { reasons.append(FL("\(failures.noData) 个无数据")) }
        if failures.budgetExhausted > 0 { reasons.append(FL("\(failures.budgetExhausted) 个已达读取上限")) }
        if failures.other > 0 { reasons.append(FL("\(failures.other) 个其他原因")) }
        let joined = reasons.joined(separator: FL("，"))
        return failures.total == 1
            ? FL("1 个视频没有读出画面（\(joined)）")
            : FL("\(failures.total) 个视频没有读出画面（\(joined)）")
    }

    static func bytes(_ count: Int64) -> String { ByteCountFormatter.string(fromByteCount: count, countStyle: .file) }

    /// How long the finished figure stays.
    static let doneDuration: Duration = .seconds(6)
}

// MARK: - Order and filter

enum DriveBrowserOrdering {
    /// A case-, width- and accent-insensitive substring match on the file name (an empty filter matches everything).
    static func matches(_ name: String, filter: String) -> Bool {
        let needle = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return true }
        return name.range(of: needle, options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive]) != nil
    }

    /// Folders first, then by the chosen field (names in episode order for series videos sharing title key and season,
    /// else natural order on whitespace-collapsed width-folded names: 2 before 10). Subtitle files only when `showsSubtitles`.
    static func visible(_ entries: [NetworkShareEntry], sort: DriveBrowserSort, filter: String, showsSubtitles: Bool,
                        parents: [String] = []) -> [NetworkShareEntry] {
        let kept = entries.filter { ($0.kind != .subtitle || showsSubtitles) && matches($0.name, filter: filter) }
        if sort.field != .name {
            return kept.sorted { lhs, rhs in
                if (lhs.kind == .folder) != (rhs.kind == .folder) { return lhs.kind == .folder }
                let order: ComparisonResult
                switch sort.field {
                case .name: order = .orderedSame
                case .modified: order = compare(lhs.modified?.timeIntervalSince1970, rhs.modified?.timeIntervalSince1970)
                case .size: order = compare(lhs.size.map(Double.init), rhs.size.map(Double.init))
                }
                // Equal values keep the name order whichever way the list runs.
                if order == .orderedSame {
                    let cmp = compareFoldedNames(lhs.name, rhs.name)
                    return cmp == .orderedAscending
                }
                return sort.ascending ? order == .orderedAscending : order == .orderedDescending
            }
        }

        // Precompute a strict total sort key per entry (O(N) parses, mathematically transitive):
        // videos parsing to the same (titleKey, season) with episode numbers share their group's smallest folded name
        // as anchor so they stay contiguous and sort strictly by (season, episode, episodeEnd, fraction).
        struct GroupKey: Hashable {
            let titleKey: String
            let season: Int
        }
        struct EntryKey {
            let entry: NetworkShareEntry
            let isFolder: Bool
            let foldedName: String
            let group: GroupKey?
            let season: Int
            let episode: Int
            let episodeEnd: Int
            let fracWhole: Int
            let fracHundredths: Int
        }

        var keys: [EntryKey] = []
        keys.reserveCapacity(kept.count)
        var groupCounts: [GroupKey: Int] = [:]
        var groupAnchors: [GroupKey: String] = [:]

        for entry in kept {
            let isFolder = entry.kind == .folder
            let folded = MediaTitleParser.collapsedWidthFoldedName(entry.name)
            if !isFolder, DriveItemKind(entry) == .video {
                let parsed = MediaTitleParser.parse(name: entry.name, isFolder: false, parents: parents)
                let frac = Self.fractionalSortKey(parsed.fractionalEpisode)
                if parsed.episode != nil || frac != nil {
                    let season = parsed.season ?? Int.min
                    let group = GroupKey(titleKey: parsed.titleKey, season: season)
                    groupCounts[group, default: 0] += 1
                    if let existing = groupAnchors[group] {
                        if folded.localizedStandardCompare(existing) == .orderedAscending {
                            groupAnchors[group] = folded
                        }
                    } else {
                        groupAnchors[group] = folded
                    }
                    let ep = parsed.episode ?? Int.max
                    let epEnd = parsed.episode.map { ($0 == parsed.episodeEnd ? nil : parsed.episodeEnd) ?? $0 } ?? Int.max
                    keys.append(EntryKey(
                        entry: entry, isFolder: false, foldedName: folded, group: group,
                        season: season, episode: ep, episodeEnd: epEnd,
                        fracWhole: frac?.0 ?? Int.max, fracHundredths: frac?.1 ?? Int.max
                    ))
                    continue
                }
            }
            keys.append(EntryKey(
                entry: entry, isFolder: isFolder, foldedName: folded, group: nil,
                season: Int.max, episode: Int.max, episodeEnd: Int.max,
                fracWhole: Int.max, fracHundredths: Int.max
            ))
        }

        keys.sort { lhs, rhs in
            if lhs.isFolder != rhs.isFolder { return lhs.isFolder }
            let lhsGroup: GroupKey? = lhs.group.flatMap { (groupCounts[$0] ?? 0) >= 2 ? $0 : nil }
            let rhsGroup: GroupKey? = rhs.group.flatMap { (groupCounts[$0] ?? 0) >= 2 ? $0 : nil }

            let order: ComparisonResult
            if let lg = lhsGroup, let rg = rhsGroup, lg == rg {
                if lhs.season != rhs.season {
                    order = lhs.season < rhs.season ? .orderedAscending : .orderedDescending
                } else if lhs.episode != rhs.episode {
                    order = lhs.episode < rhs.episode ? .orderedAscending : .orderedDescending
                } else if lhs.episodeEnd != rhs.episodeEnd {
                    order = lhs.episodeEnd < rhs.episodeEnd ? .orderedAscending : .orderedDescending
                } else if lhs.fracWhole != rhs.fracWhole {
                    order = lhs.fracWhole < rhs.fracWhole ? .orderedAscending : .orderedDescending
                } else if lhs.fracHundredths != rhs.fracHundredths {
                    order = lhs.fracHundredths < rhs.fracHundredths ? .orderedAscending : .orderedDescending
                } else {
                    order = Self.compareFoldedNames(lhs.entry.name, rhs.entry.name, lhsFolded: lhs.foldedName, rhsFolded: rhs.foldedName)
                }
            } else {
                let lhsAnchor = lhsGroup.flatMap { groupAnchors[$0] } ?? lhs.foldedName
                let rhsAnchor = rhsGroup.flatMap { groupAnchors[$0] } ?? rhs.foldedName
                let anchorCmp = lhsAnchor.localizedStandardCompare(rhsAnchor)
                if anchorCmp != .orderedSame {
                    order = anchorCmp
                } else if lhsGroup != rhsGroup {
                    let lt = lhsGroup?.titleKey ?? ""
                    let rt = rhsGroup?.titleKey ?? ""
                    if lt != rt {
                        order = lt < rt ? .orderedAscending : .orderedDescending
                    } else {
                        let ls = lhsGroup?.season ?? Int.max
                        let rs = rhsGroup?.season ?? Int.max
                        order = ls == rs ? .orderedSame : (ls < rs ? .orderedAscending : .orderedDescending)
                    }
                } else {
                    order = Self.compareFoldedNames(lhs.entry.name, rhs.entry.name, lhsFolded: lhs.foldedName, rhsFolded: rhs.foldedName)
                }
            }
            if order == .orderedSame {
                return Self.compareFoldedNames(lhs.entry.name, rhs.entry.name, lhsFolded: lhs.foldedName, rhsFolded: rhs.foldedName) == .orderedAscending
            }
            return sort.ascending ? order == .orderedAscending : order == .orderedDescending
        }
        return keys.map(\.entry)
    }

    private static func fractionalSortKey(_ label: String?) -> (Int, Int)? {
        guard let label else { return nil }
        let parts = label.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, let whole = Int(parts[0]) else { return nil }
        let fracStr = String(parts[1])
        guard (1...2).contains(fracStr.count), fracStr.allSatisfy({ $0.isASCII && $0.isNumber }),
              let rawFrac = Int(fracStr) else { return nil }
        return (whole, fracStr.count == 1 ? rawFrac * 10 : rawFrac)
    }

    private static func compareFoldedNames(_ lhsRaw: String, _ rhsRaw: String,
                                           lhsFolded: String? = nil, rhsFolded: String? = nil) -> ComparisonResult {
        let lf = lhsFolded ?? MediaTitleParser.collapsedWidthFoldedName(lhsRaw)
        let rf = rhsFolded ?? MediaTitleParser.collapsedWidthFoldedName(rhsRaw)
        let cmp = lf.localizedStandardCompare(rf)
        if cmp != .orderedSame { return cmp }
        return lhsRaw.localizedStandardCompare(rhsRaw)
    }

    /// Unknown values sort before known ones when ascending.
    private static func compare(_ a: Double?, _ b: Double?) -> ComparisonResult {
        guard let a, let b else { return a == nil && b == nil ? .orderedSame : (a == nil ? .orderedAscending : .orderedDescending) }
        return a == b ? .orderedSame : (a < b ? .orderedAscending : .orderedDescending)
    }

    /// The subtitle files a folder holds (the empty-folder hint counts them when they are hidden).
    static func subtitleCount(_ entries: [NetworkShareEntry]) -> Int { entries.filter { $0.kind == .subtitle }.count }
}

// MARK: - Notices

enum DriveFolderNotices {
    /// 当前网络按流量计费: while the path is metered and the user did not choose 仍然读取.
    static func showsMetered(_ status: DrivePictureSessionStatus) -> Bool { status.isMetered && !status.meteredReadsAllowed }

    /// The history notice shows while history is off and has not been answered in this session for this host.
    static func showsHistoryOff(persistHistory: Bool, acknowledged: Bool) -> Bool { !persistHistory && !acknowledged }

    /// The online-matching consent notice is hidden inside NAS & Media Library while play history is off, because the
    /// history-off notice already states that no posters are looked up. Acknowledgement is still required once history turns on.
    static func showsOnlineNotice(showsOnlinePosterNotice: Bool, persistHistory: Bool) -> Bool {
        showsOnlinePosterNotice && persistHistory
    }

    /// Connection errors keep the last listing on screen (dimmed) instead of replacing it.
    static func isConnectionLoss(_ error: Error) -> Bool {
        guard let error = error as? FlayerError else { return false }
        return error.category == .network || error.category == .timeout
    }
}

// MARK: - Window size of the overlay host

enum DriveBrowserOverlaySize {
    static let maximum = CGSize(width: 1040, height: 680)
    static let minimum = CGSize(width: 600, height: 400)

    /// `min(window - 2 x FlayerSpace.xl, 1040 x 680)`, never smaller than 600 x 400.
    static func size(in window: CGSize, inset: CGFloat) -> CGSize {
        CGSize(width: max(minimum.width, min(window.width - inset * 2, maximum.width)),
               height: max(minimum.height, min(window.height - inset * 2, maximum.height)))
    }
}

// MARK: - Settings: one switch per drive (spec 3.3)

/// The rows of 设置 › 网络 › NAS 与媒体服务器 that switch frame reading, one per drive: the drives the app has registered (QuarkFS, WebDAV, PikPak)
/// and, for a saved WebDAV server whose provider is not registered yet, the server itself. Each drive once, in that order.
enum DriveFrameReadingRows {
    struct Row: Identifiable, Equatable {
        var id: String
        var title: String
    }

    static func make(providers: [(id: String, title: String)], servers: [FlayerWebDAVServer]) -> [Row] {
        var rows: [Row] = []
        for provider in providers where !rows.contains(where: { $0.id == provider.id }) { rows.append(Row(id: provider.id, title: provider.title)) }
        for server in servers where !rows.contains(where: { $0.id == server.driveID }) { rows.append(Row(id: server.driveID, title: server.name)) }
        return rows
    }
}
