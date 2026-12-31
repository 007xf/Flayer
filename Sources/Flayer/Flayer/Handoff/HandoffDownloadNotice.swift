import SwiftUI

/// The home screen's "downloaded" notice: one line and two chip buttons on the shared inline notice, under the update notice.
/// Shows nothing while no download has finished. The list lives in memory only (`HandoffArrivalWatcher.arrivals`).
struct HandoffDownloadNotice: View {
    let watcher: HandoffArrivalWatcher
    var excluding: Set<UUID> = []

    var body: FlayerInlineNotice? {
        let arrivals = HandoffCandidateRules.plainArrivals(watcher.arrivals, excluding: excluding)
        guard let newest = arrivals.first else { return nil }
        return FlayerInlineNotice(text: Self.text(for: arrivals), actions: arrivals.count == 1
                ? [FlayerNoticeAction(title: FL("播放", context: "notice"), isPrimary: true) { if watcher.arrivals.contains(newest) { watcher.play(newest) } },
                   FlayerNoticeAction(title: FL("忽略")) { watcher.dismiss(newest) }]
                : [FlayerNoticeAction(title: FL("全部播放"), isPrimary: true) { watcher.playAll(arrivals) },
                   FlayerNoticeAction(title: FL("忽略")) { for item in arrivals { watcher.dismiss(item) } }])
    }

    /// Longest file name shown before the middle is cut (the notice wraps, so a name is cut before it is put in the sentence).
    static let nameLimit = 40

    /// `name` cut in the middle with an ellipsis when it is longer than `limit` characters.
    static func shortened(_ name: String, limit: Int = nameLimit) -> String {
        guard name.count > limit, limit > 1 else { return name }
        let head = limit / 2, tail = limit - 1 - head
        return String(name.prefix(head)) + "…" + String(name.suffix(tail))
    }

    /// The sentence: the one file, or the count and the file found first. `arrivals` is newest first.
    static func text(for arrivals: [HandoffArrival]) -> String {
        guard let first = arrivals.last else { return "" }
        let name = shortened(first.name)
        if arrivals.count == 1 { return FL("“\(verbatim: name)”下载好了。") }
        return FL("\(arrivals.count) 个视频下载好了：\(verbatim: name) 等")
    }
}

struct HandoffCandidatePrompt: Equatable {
    let requestID: UUID
    let resourceTitle: String
    let candidates: [HandoffArrival]
}

@MainActor enum HandoffCandidateRules {
    /// One prompt at a time, but protect every pending candidate from the ordinary notice's play/dismiss actions.
    struct Partition: Equatable {
        var prompt: HandoffCandidatePrompt?
        var candidateIDs: Set<UUID> = []
    }

    static func partition(entries: [PanSouHandoffLog.Entry], candidates: (UUID) -> [HandoffArrival]) -> Partition {
        var result = Partition()
        // Both collections are newest first. A rejection belongs only to the request it answered.
        for entry in entries where entry.phase == .handedOff {
            let items = candidates(entry.id).filter { !entry.rejectedArrivals.contains($0.id) }
            guard !items.isEmpty else { continue }
            if result.prompt == nil {
                result.prompt = HandoffCandidatePrompt(requestID: entry.id, resourceTitle: entry.title, candidates: items)
            }
            result.candidateIDs.formUnion(items.map(\.id))
        }
        return result
    }

    static func prompt(entries: [PanSouHandoffLog.Entry], candidates: (UUID) -> [HandoffArrival]) -> HandoffCandidatePrompt? {
        partition(entries: entries, candidates: candidates).prompt
    }

    static func plainArrivals(_ all: [HandoffArrival], excluding candidateIDs: Set<UUID>) -> [HandoffArrival] {
        candidateIDs.isEmpty ? all : all.filter { !candidateIDs.contains($0.id) }
    }

    static func text(for prompt: HandoffCandidatePrompt) -> String {
        guard let first = prompt.candidates.first else { return "" }
        let title = HandoffDownloadNotice.shortened(prompt.resourceTitle)
        if prompt.candidates.count == 1 {
            let name = HandoffDownloadNotice.shortened(first.name)
            return FL("网盘里出现了新视频“\(verbatim: name)”。它是你交给夸克保存的“\(verbatim: title)”吗？")
        }
        return FL("网盘里出现了 \(prompt.candidates.count) 个新视频，其中可能有你交给夸克保存的“\(verbatim: title)”。")
    }

    static var staleText: String { FL("这个视频已不在候选里，请重新选择。") }
}
