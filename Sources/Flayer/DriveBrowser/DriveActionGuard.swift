import Foundation

// A row's URL deliberately survives a refresh (selection, focus, watch history). It is not
// enough to authorise an action captured by a menu, a lazy row or an old detail binding.
extension NASBrowserState {
    func isCurrentActionEntry(_ entry: NetworkShareEntry) -> Bool {
        // Synthesised equality also checks kind, name, size, modified, itemID, ETag and
        // helperFrameScope, including a change to or from nil. Reuse the O(1) listing index.
        listedEntry(for: entry.id) == entry
    }

    /// A stale target cancels the action; stale neighbours only drop out of the queue.
    /// Never substitute a new version at the same URL. Preserve the caller's visible order.
    func playbackRows(for target: NetworkShareEntry, queue: [NetworkShareEntry]?) -> [NetworkShareEntry]? {
        guard target.kind == .media else { return nil }
        // Standalone callers can supply a complete queue before the browser has ever had a
        // listing. Clearing a folder (including removing its last item) cannot reopen this path.
        let standalone = files.isEmpty && filesRevision == 0 && navigationGeneration == 0
        if standalone {
            guard let queue, queue.contains(target) else { return nil }
        }

        var discovered: Set<NetworkShareEntry>?
        func accepts(_ row: NetworkShareEntry) -> Bool {
            if standalone { return true }
            if let current = listedEntry(for: row.id) { return current == row }
            // Only the active detail can vouch for a discovered sibling-season row.
            // Its snapshot must never override a missing or changed row of this folder.
            guard queue != nil, let detail,
                  row.url.deletingLastPathComponent() != detail.entry.url.deletingLastPathComponent() else { return false }
            if discovered == nil { discovered = Set(detail.binding.entries.values) }
            return discovered?.contains(row) == true
        }

        guard accepts(target) else { return nil }
        return (queue ?? files).filter {
            $0.kind == .media && !PlaylistStore.isPlaylistFile($0.url) && accepts($0)
        }
    }
}
