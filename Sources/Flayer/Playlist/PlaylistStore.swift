import Foundation

/// Sort orders supported by the playlist window.
public enum PlaylistSortOrder: String, CaseIterable, Sendable {
    case name
    case path
    case dateModified
    case duration
    case fileName
    case fileExtension
    case fileSize
    case folder
}

/// The classic playlist ("playlist window" + main play queue).
///
/// Semantics mirror the classic command-line switches and playlist window:
/// - /add    -> add(contentsOf:) appends at the end of the list
/// - /insert -> insertNext(contentsOf:) inserts right after the playing item
/// - sort/randomize switches are exposed as sortByName()/randomize()
/// - repeat/shuffle modes mirror the ID_REPEAT / ID_SHUFFLE commands
///
/// The Lead's AppState owns playback; this store only decides *what* should be
/// played and notifies through onRequestPlay. Writes are debounced and persisted
/// as JSON in Application Support/Flayer/playlist.json.
@MainActor
public final class PlaylistStore: ObservableObject {
    // MARK: Published state

    @Published public private(set) var items: [MediaSource] = []
    @Published public private(set) var currentIndex: Int = -1
    @Published public var shuffleEnabled: Bool = false {
        didSet {
            if oldValue != shuffleEnabled { shuffleHistory.removeAll() }
            if !isRestoring { persistSoon() }
        }
    }
    @Published public var repeatMode: RepeatMode = .none {
        didSet {
            if !isRestoring {
                onRepeatModeChanged?(repeatMode)
                persistSoon()
            }
        }
    }
    /// True while the command line requested /add or /insert so the UI can keep
    /// the playlist visible and not replace it.
    @Published public var isPlaylistMode: Bool = false
    @Published public private(set) var lastError: String?

    // MARK: Callbacks

    /// Called by play(at:)/playItem(_:) when playback should switch to an item.
    public var onRequestPlay: ((MediaSource) -> Void)?
    /// Lets AppState keep PlaybackEngine.repeatMode in sync (RepeatMode lives in Media core).
    public var onRepeatModeChanged: ((RepeatMode) -> Void)?

    // MARK: Private state

    private let fileURL: URL
    private let preferences: UserDefaults?

    /// Location of the persisted playlist JSON (File > Open Playlist Storage Folder).
    public var storageURL: URL { fileURL }
    private var saveTask: Task<Void, Never>?
    private var autosaveWasCleared = false
    private var isRestoring = false
    // Rows move when the user inserts, sorts, or drags an item. History tracks files, not row offsets.
    private var shuffleHistory: [UUID] = []
    /// Durations parsed from playlist files (#EXTINF / PLS Length), keyed by item id.
    private var knownDurations: [UUID: Double] = [:]

    // MARK: Supported media extensions

    /// Container extensions classic players can open as media (audio, video and streams).
    nonisolated public static let mediaExtensions: Set<String> = [
        "mp4", "m4v", "mkv", "avi", "mov", "qt", "wmv", "asf", "flv", "f4v", "webm",
        "ts", "m2ts", "mts", "tp", "trp", "m2t", "mpg", "mpeg", "mpe", "m1v", "m2v",
        "vob", "ifo", "rm", "rmvb", "ogv", "ogm", "3gp", "3g2", "divx", "xvid", "mxf",
        "wtv", "dvr-ms", "dat", "iso", "bdmv", "mka", "mk3d",
        "mp3", "mp2", "mpa", "m4a", "aac", "ac3", "eac3", "dts", "flac", "ape", "wav",
        "wma", "ogg", "oga", "opus", "wv", "mpc", "tak", "tta", "alac", "aiff", "aif",
        "aifc", "mid", "midi", "dsf", "dff", "ra", "au", "snd", "caf", "amr", "spx",
        "cue", "m3u", "m3u8", "pls", "asx", "wpl", "xspf"
    ]

    nonisolated public static func isMediaFile(_ url: URL) -> Bool {
        mediaExtensions.contains(url.pathExtension.lowercased())
    }

    nonisolated public static let audioExtensions: Set<String> = [
        "mp3", "mp2", "mpa", "m4a", "aac", "ac3", "eac3", "dts", "flac", "ape", "wav", "wma", "ogg", "oga", "opus", "wv",
        "mpc", "tak", "tta", "alac", "aiff", "aif", "aifc", "mid", "midi", "dsf", "dff", "ra", "au", "snd", "caf", "amr", "spx", "mka"
    ]
    nonisolated public static let playlistExtensions: Set<String> = ["cue", "m3u", "m3u8", "pls", "asx", "wpl", "xspf"]

    nonisolated public static func isAudioFile(_ url: URL) -> Bool { audioExtensions.contains(url.pathExtension.lowercased()) }
    nonisolated public static func isPlaylistFile(_ url: URL) -> Bool { playlistExtensions.contains(url.pathExtension.lowercased()) }

    // MARK: Init / persistence

    /// Default persistence location:
    /// ~/Library/Application Support/Flayer/playlist.json
    public static var defaultFileURL: URL {
        let base = FlayerStorageLocations.applicationSupport
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("playlist.json")
    }

    public convenience init(fileURL: URL? = nil, defaults: UserDefaults = .standard, persistHistory: Bool = true) {
        self.init(fileURL: fileURL, preferences: defaults, persistHistory: persistHistory)
    }

    init(fileURL: URL?, preferences: UserDefaults?, persistHistory: Bool) {
        self.fileURL = fileURL ?? PlaylistStore.defaultFileURL
        self.preferences = preferences
        self.autosaveEnabled = preferences?.object(forKey: "flayer.playlist.autosave") as? Bool ?? true
        self.persistHistory = persistHistory
        if persistHistory { restoreFromDisk() }
        else { clearAutosave() }
    }

    private struct SavedState: Codable {
        var version: Int = 1
        var items: [MediaSource] = []
        var currentIndex: Int = -1
        var shuffleEnabled: Bool = false
        var repeatMode: RepeatMode = .none
        var isPlaylistMode: Bool = false
    }

    private func restoreFromDisk() {
        guard persistHistory, let data = try? Data(contentsOf: fileURL),
              let state = try? JSONDecoder().decode(SavedState.self, from: data) else { return }
        isRestoring = true
        // A saved list written before the hand-off existed may hold a magnet link or a .torrent file; those are not kept.
        let saved = PlaylistHandoffGuard.allowed(state.items)
        // The saved index counts the dropped items too: it moves up by the number of dropped items before it, so it keeps
        // pointing at the same item (or, when that one was dropped, at the next one kept).
        let oldIndex = max(0, min(state.currentIndex, state.items.count - 1))
        let keptBefore = state.items.prefix(oldIndex).filter { !PlaylistHandoffGuard.isRecognised($0.url) }.count
        shuffleHistory.removeAll()
        items = saved
        currentIndex = saved.isEmpty ? -1 : min(keptBefore, saved.count - 1)
        shuffleEnabled = state.shuffleEnabled
        repeatMode = state.repeatMode
        isPlaylistMode = state.isPlaylistMode
        isRestoring = false
    }

    /// Re-reads the persisted playlist (used after external edits).
    public func reloadFromDisk() {
        restoreFromDisk()
    }

    /// 自动保存列表: when off the list lives only for this session.
    public var autosaveEnabled: Bool {
        didSet {
            preferences?.set(autosaveEnabled, forKey: "flayer.playlist.autosave")
            if !autosaveEnabled {
                saveTask?.cancel(); saveTask = nil
            } else if !oldValue {
                // Turning autosave on commits the session's list right away. The debounce only
                // coalesces bursts of edits, and its delay starts once the main actor runs the
                // save task, so a busy main thread would otherwise hold the save back.
                autosaveNow()
            } else {
                persistSoon()
            }
        }
    }

    /// The playback history privacy setting also gates playlist persistence.
    var persistHistory: Bool {
        didSet {
            if !persistHistory { clearAutosave() }
            else if !oldValue { persistSoon() }
        }
    }

    func clearAutosave() {
        saveTask?.cancel()
        saveTask = nil
        autosaveWasCleared = true
        try? FileManager.default.removeItem(at: fileURL)
    }

    private func autosaveNow() {
        guard autosaveEnabled, !autosaveWasCleared else { return }
        saveNow()
    }

    private func persistSoon() {
        autosaveWasCleared = false
        guard autosaveEnabled, persistHistory else { return }
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            self?.autosaveNow()
        }
    }

    /// Writes the playlist immediately.
    public func saveNow() {
        guard persistHistory else { return }
        saveTask?.cancel()
        saveTask = nil
        autosaveWasCleared = false
        let savedItems = items.compactMap(MediaPersistence.source)
        let savedIndex = currentItem.flatMap { item in savedItems.firstIndex { $0.id == item.id } } ?? -1
        let state = SavedState(items: savedItems, currentIndex: savedIndex,
                               shuffleEnabled: shuffleEnabled, repeatMode: repeatMode,
                               isPlaylistMode: isPlaylistMode)
        do {
            let data = try JSONEncoder.pretty.encode(state)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            lastError = error.localizedDescription
            Log.app.error("Playlist save failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Do not reload the queue or reopen the playing item. Retain IDs, the current row,
    /// overrides, durations and shuffle history; commit through the normal privacy gates.
    func followOrganizer(_ receipt: LocalFileOrganizer.Receipt, root: URL, playing: MediaSource?) -> MediaSource? {
        guard receipt.action == .move, receipt.phase == .applied || receipt.phase == .undone else { return playing }
        var paths: [String: URL] = [:]
        for entry in receipt.entries {
            guard let to = entry.to else { continue }
            let (old, new) = receipt.phase == .undone ? (to, entry.from) : (entry.from, to)
            let destination = root.appendingPathComponent(new, isDirectory: false)
            for path in OrganizerLibraryIndex.variants(root.standardizedFileURL.path + "/" + old) {
                paths[path] = destination
            }
        }
        func moved(_ url: URL?) -> URL? {
            guard let url, url.isFileURL, ["", "localhost"].contains((url.host ?? "").lowercased()) else { return nil }
            return paths[url.standardizedFileURL.path]
        }
        func remap(_ source: MediaSource) -> MediaSource {
            var item = source
            if source.isLocalFile, let next = moved(source.url) { item.url = next }
            if let next = moved(source.subtitleURL) { item.subtitleURL = next }
            if let next = moved(source.audioURL) { item.audioURL = next }
            return item
        }
        let updated = items.map(remap)
        if updated != items {
            items = updated
            autosaveNow()
        }
        return playing.map(remap)
    }

    /// Flush pending writes (called on app termination).
    public func flush() {
        saveTask?.cancel(); saveTask = nil
        autosaveNow()
    }

    // MARK: Item access

    public var currentItem: MediaSource? {
        guard items.indices.contains(currentIndex) else { return nil }
        return items[currentIndex]
    }

    /// Convenience alias used by views.
    public var currentSource: MediaSource? { currentItem }

    public var isEmpty: Bool { items.isEmpty }

    public func item(at index: Int) -> MediaSource? {
        items.indices.contains(index) ? items[index] : nil
    }

    public func index(of source: MediaSource) -> Int? {
        if let index = items.firstIndex(where: { $0.id == source.id }) { return index }
        return items.firstIndex(where: { $0.url == source.url })
    }

    /// Duration in seconds when it was announced by the imported playlist file.
    public func duration(for item: MediaSource) -> Double? {
        knownDurations[item.id]
    }

    public var totalKnownDuration: Double {
        items.reduce(0) { $0 + (knownDurations[$1.id] ?? 0) }
    }

    public func setKnownDuration(_ duration: Double?, for item: MediaSource) {
        if let duration {
            knownDurations[item.id] = duration
        } else {
            knownDurations.removeValue(forKey: item.id)
        }
    }

    // MARK: Mutation

    /// /add: appends items at the end of the playlist (never interrupts playback).
    public func add(contentsOf sources: [MediaSource]) {
        let sources = PlaylistHandoffGuard.allowed(sources)
        guard !sources.isEmpty else { return }
        let wasEmpty = items.isEmpty
        items.append(contentsOf: sources)
        if wasEmpty && !items.isEmpty { currentIndex = 0 }
        persistSoon()
    }

    /// Convenience aliases used by the UI layer.
    public func append(contentsOf sources: [MediaSource]) { add(contentsOf: sources) }
    public func add(_ sources: [MediaSource]) { add(contentsOf: sources) }
    public func add(_ source: MediaSource) { add(contentsOf: [source]) }
    public func append(_ source: MediaSource) { add(contentsOf: [source]) }

    public func add(contentsOf sources: [MediaSource], at index: Int) {
        let sources = PlaylistHandoffGuard.allowed(sources)
        guard !sources.isEmpty else { return }
        let insertion = max(0, min(index, items.count))
        items.insert(contentsOf: sources, at: insertion)
        if currentIndex >= insertion { currentIndex += sources.count }
        if currentIndex < 0 && !items.isEmpty { currentIndex = 0 }
        persistSoon()
    }

    /// /insert: inserts the items just below the item being played, or at the
    /// end of the playlist when nothing is playing.
    public func insertNext(contentsOf sources: [MediaSource]) {
        let sources = PlaylistHandoffGuard.allowed(sources)
        guard !sources.isEmpty else { return }
        let insertion = (currentIndex >= 0 && currentIndex < items.count) ? currentIndex + 1 : items.count
        items.insert(contentsOf: sources, at: insertion)
        if currentIndex < 0 && !items.isEmpty { currentIndex = 0 }
        persistSoon()
    }

    public func insertNext(_ sources: [MediaSource]) { insertNext(contentsOf: sources) }

    /// Replaces the whole playlist.
    public func load(sources: [MediaSource]) {
        let sources = PlaylistHandoffGuard.allowed(sources)
        items = sources
        currentIndex = sources.isEmpty ? -1 : 0
        shuffleHistory.removeAll()
        persistSoon()
    }

    public func load(urls: [URL]) {
        load(sources: urls.map { MediaSource(url: $0) })
    }

    /// Selects an existing item (or appends it when not part of the playlist).
    public func setCurrent(_ source: MediaSource) {
        if let index = index(of: source) {
            currentIndex = index
        } else if PlaylistHandoffGuard.isRecognised(source.url) {
            return
        } else {
            items.append(source)
            currentIndex = items.count - 1
        }
        persistSoon()
    }

    /// Sets currentIndex without starting playback (used by AppState after it
    /// already called play(source:)); no onRequestPlay callback is fired.
    public func playNext(source: MediaSource) {
        setCurrent(source)
    }

    /// Selects the item at index and asks AppState to play it.
    public func play(at index: Int) {
        guard items.indices.contains(index) else { return }
        currentIndex = index
        persistSoon()
        onRequestPlay?(items[index])
    }

    public func playItem(_ source: MediaSource) {
        setCurrent(source)
        if let item = currentItem { onRequestPlay?(item) }
    }

    /// Availability for user-initiated navigation; the menu and every transport share this policy.
    public var canGoNext: Bool {
        guard items.indices.contains(currentIndex) else { return false }
        return currentIndex < items.count - 1 || repeatMode != .none || (shuffleEnabled && items.count > 1)
    }
    public var canGoPrevious: Bool {
        guard items.indices.contains(currentIndex) else { return false }
        return currentIndex > 0 || (shuffleEnabled && shuffleHistory.contains { $0 != currentItem?.id })
    }
    public func requestNext() {
        if let item = next() { onRequestPlay?(item) }
    }
    public func requestPrevious() {
        if let item = previous() { onRequestPlay?(item) }
    }

    /// The item next() will return, without advancing. nil when shuffle makes
    /// the choice random or the list ends with repeat off.
    public var upcomingItem: MediaSource? {
        guard items.count > 1, !shuffleEnabled, items.indices.contains(currentIndex) else { return nil }
        if currentIndex + 1 < items.count { return items[currentIndex + 1] }
        return repeatMode == .none ? nil : items[0]
    }

    /// Advances to the next item. Returns nil at the end of the list when
    /// repeat is off (AppState then stops / applies its loop setting).
    public func next() -> MediaSource? {
        guard !items.isEmpty else { return nil }
        guard items.count > 1 else {
            guard repeatMode != .none else { return nil }
            currentIndex = 0
            return items[0]
        }
        var target: Int
        if shuffleEnabled {
            let candidates = items.indices.filter { $0 != currentIndex }
            target = candidates.randomElement() ?? 0
            if let current = currentItem {
                shuffleHistory.append(current.id)
                if shuffleHistory.count > 1000 { shuffleHistory.removeFirst(shuffleHistory.count - 1000) }
            }
        } else {
            target = currentIndex + 1
            if target >= items.count {
                guard repeatMode != .none else { return nil }
                target = 0
            }
        }
        currentIndex = target
        persistSoon()
        return items[target]
    }

    /// Steps back through the playlist (shuffle history aware).
    public func previous() -> MediaSource? {
        guard canGoPrevious else { return nil }
        if shuffleEnabled {
            while let id = shuffleHistory.popLast() {
                if id != currentItem?.id, let row = items.firstIndex(where: { $0.id == id }) {
                    currentIndex = row
                    persistSoon()
                    return items[row]
                }
            }
        }
        let target = currentIndex - 1
        guard items.indices.contains(target) else { return nil }
        currentIndex = target
        persistSoon()
        return items[target]
    }

    @discardableResult
    public func remove(at index: Int) -> MediaSource? {
        guard items.indices.contains(index) else { return nil }
        let removed = items.remove(at: index)
        knownDurations.removeValue(forKey: removed.id)
        if items.isEmpty {
            currentIndex = -1
        } else if index < currentIndex {
            currentIndex -= 1
        } else if index == currentIndex {
            currentIndex = min(currentIndex, items.count - 1)
        }
        shuffleHistory.removeAll(where: { $0 == removed.id })
        persistSoon()
        return removed
    }

    public func remove(atOffsets offsets: IndexSet) {
        for index in offsets.sorted(by: >) { _ = remove(at: index) }
    }

    public func remove(ids: Set<UUID>) {
        for (index, item) in items.enumerated().reversed() where ids.contains(item.id) {
            _ = remove(at: index)
        }
    }

    @discardableResult
    public func removeCurrent() -> MediaSource? {
        guard currentIndex >= 0 else { return nil }
        return remove(at: currentIndex)
    }

    /// Removes every item (clear playlist window).
    public func clear() {
        items.removeAll()
        currentIndex = -1
        knownDurations.removeAll()
        shuffleHistory.removeAll()
        persistSoon()
    }

    public func removeAll() { clear() }

    /// Changes the playlist label only; never renames or deletes a media file.
    public func setTitle(_ title: String, for ids: Set<UUID>) {
        let clean = String(title.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.map(String.init).joined().prefix(500))
        for index in items.indices where ids.contains(items[index].id) { items[index].title = clean }
        persistSoon()
    }

    /// Moves one row (drag reorder).
    public func move(from source: Int, to destination: Int) {
        guard items.indices.contains(source) else { return }
        let currentID = currentItem?.id
        let item = items.remove(at: source)
        let clamped = max(0, min(destination, items.count))
        items.insert(item, at: clamped)
        restoreCurrent(id: currentID)
        persistSoon()
    }

    /// Moves a set of rows (SwiftUI List onMove uses IndexSet).
    public func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        let moving = source.sorted().compactMap { items.indices.contains($0) ? items[$0] : nil }
        guard !moving.isEmpty else { return }
        let currentID = currentItem?.id
        for index in source.sorted(by: >) where items.indices.contains(index) {
            items.remove(at: index)
        }
        var insertIndex = destination
        for index in source.sorted() where index < destination { insertIndex -= 1 }
        insertIndex = max(0, min(insertIndex, items.count))
        items.insert(contentsOf: moving, at: insertIndex)
        restoreCurrent(id: currentID)
        persistSoon()
    }

    private func restoreCurrent(id: UUID?) {
        if let id, let index = items.firstIndex(where: { $0.id == id }) {
            currentIndex = index
        } else {
            currentIndex = items.isEmpty ? -1 : min(currentIndex, items.count - 1)
        }
    }

    // MARK: Sorting / randomize

    /// Sorts the playlist by display name (the /sort command).
    public func sortByName() {
        sort(by: .name)
    }

    public func sort(by order: PlaylistSortOrder, ascending: Bool = true) {
        guard items.count > 1 else { return }
        let currentID = currentItem?.id
        let sorted: [MediaSource]
        switch order {
        case .name:
            sorted = items.sorted { lhs, rhs in
                let result = lhs.displayTitle.localizedStandardCompare(rhs.displayTitle)
                return ascending ? result == .orderedAscending : result == .orderedDescending
            }
        case .path:
            sorted = items.sorted { lhs, rhs in
                let result = lhs.url.path.localizedStandardCompare(rhs.url.path)
                return ascending ? result == .orderedAscending : result == .orderedDescending
            }
        case .dateModified:
            let dates = items.map { item -> Date in
                (try? FileManager.default.attributesOfItem(atPath: item.url.path)[.modificationDate] as? Date) ?? .distantPast
            }
            let indexed = Array(items.enumerated())
            let sortedIndexed = indexed.sorted { lhs, rhs in
                let l = dates[lhs.offset], r = dates[rhs.offset]
                return ascending ? l < r : l > r
            }
            sorted = sortedIndexed.map { $0.element }
        case .duration:
            sorted = items.sorted { lhs, rhs in
                let l = knownDurations[lhs.id] ?? 0, r = knownDurations[rhs.id] ?? 0
                return ascending ? l < r : l > r
            }
        case .fileName, .fileExtension, .folder:
            func key(_ source: MediaSource) -> String {
                switch order {
                case .fileName: return source.url.lastPathComponent
                case .fileExtension: return source.url.pathExtension.lowercased()
                default: return source.url.deletingLastPathComponent().path
                }
            }
            sorted = items.sorted { lhs, rhs in
                let result = key(lhs).localizedStandardCompare(key(rhs))
                if result == .orderedSame {
                    return lhs.displayTitle.localizedStandardCompare(rhs.displayTitle) == (ascending ? .orderedAscending : .orderedDescending)
                }
                return result == (ascending ? .orderedAscending : .orderedDescending)
            }
        case .fileSize:
            let sizes = Dictionary(items.map { item in
                (item.id, item.url.isFileURL ? ((try? item.url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? -1) : -1)
            }, uniquingKeysWith: { first, _ in first })
            sorted = items.sorted { lhs, rhs in
                let l = sizes[lhs.id] ?? -1, r = sizes[rhs.id] ?? -1
                if l == r { return lhs.displayTitle.localizedStandardCompare(rhs.displayTitle) == (ascending ? .orderedAscending : .orderedDescending) }
                return ascending ? l < r : l > r
            }
        }
        items = sorted
        restoreCurrent(id: currentID)
        persistSoon()
    }

    /// The /randomize command: shuffles every item.
    public func randomize() {
        guard items.count > 1 else { return }
        let currentID = currentItem?.id
        items.shuffle()
        restoreCurrent(id: currentID)
        shuffleHistory.removeAll()
        persistSoon()
    }

    public func toggleShuffle() {
        shuffleEnabled.toggle()
    }

    /// Cycles repeat off -> all -> one -> off (ID_REPEAT command).
    public func cycleRepeatMode() {
        switch repeatMode {
        case .none: repeatMode = .all
        case .all: repeatMode = .one
        case .one: repeatMode = .none
        }
    }

    // MARK: Opening files / folders

    /// Opens dropped/selected URLs: expands playlist files and folders, then
    /// appends (or replaces) the playlist. Returns the imported sources.
    @discardableResult
    public func openFiles(_ urls: [URL], replace: Bool = false) -> [MediaSource] {
        var imported: [MediaSource] = []
        for url in urls {
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
                imported.append(contentsOf: folderSources(url, recursive: false))
            } else if PlaylistCodec.isPlaylistFile(url) {
                if let entries = try? PlaylistCodec.parse(url: url) {
                    for entry in entries {
                        if let duration = entry.duration { knownDurations[entry.source.id] = duration }
                        imported.append(entry.source)
                    }
                } else {
                    lastError = "Cannot parse playlist " + url.lastPathComponent
                }
            } else {
                imported.append(MediaSource(url: url))
            }
        }
        guard !imported.isEmpty else { return [] }
        if replace {
            load(sources: imported)
        } else {
            add(contentsOf: imported)
        }
        if currentIndex < 0 && !items.isEmpty { currentIndex = 0 }
        return imported
    }

    /// Opens a folder into the playlist (Ctrl+F2 / /folderdlg behavior).
    @discardableResult
    public func openFolder(_ url: URL, recursive: Bool = false) -> [MediaSource] {
        let sources = folderSources(url, recursive: recursive)
        guard !sources.isEmpty else { return [] }
        add(contentsOf: sources)
        return sources
    }

    /// Alias used by the playlist window "Add folder..." action.
    @discardableResult
    public func addFolder(url: URL, recursive: Bool = false) -> [MediaSource] {
        openFolder(url, recursive: recursive)
    }

    private func folderSources(_ folder: URL, recursive: Bool) -> [MediaSource] {
        PlaylistStore.mediaFiles(in: folder, recursive: recursive).map { url in
            var source = MediaSource(url: url)
            source.title = url.deletingPathExtension().lastPathComponent
            return source
        }
    }

    /// Enumerates playable media files inside a folder, sorted naturally.
    nonisolated public static func mediaFiles(in folder: URL, recursive: Bool = false) -> [URL] {
        (try? checkedMediaFiles(in: folder, recursive: recursive)) ?? []
    }

    /// Unlike the convenience playlist API, a library scan must not confuse an unreadable
    /// directory or cancelled traversal with a successfully empty one.
    nonisolated static func checkedMediaFiles(in folder: URL, recursive: Bool, excludingSubtrees: Set<String> = []) throws -> [URL] {
        let fm = FileManager.default
        try Task.checkCancellation()
        var results: [URL] = []
        let excludedLeafNames = Set(excludingSubtrees.map { ($0 as NSString).lastPathComponent })
        func excludes(_ url: URL) -> Bool {
            guard !excludedLeafNames.isEmpty, excludedLeafNames.contains(url.lastPathComponent) else { return false }
            return excludingSubtrees.contains("/" + url.noFollowPathComponents.joined(separator:"/"))
        }
        func add(_ url: URL) throws {
            try Task.checkCancellation()
            guard isMediaFile(url), !PlaylistCodec.isPlaylistFile(url),
                  try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { return }
            results.append(url)
        }
        if recursive {
            let root = try folder.resourceValues(forKeys: [.isDirectoryKey])
            guard root.isDirectory == true else { throw CocoaError(.fileReadUnknown) }
            var failure: Error?
            guard let walker = fm.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles, .skipsPackageDescendants], errorHandler: { _, error in
                        failure = error; return false
                    }) else { throw CocoaError(.fileReadUnknown) }
            for case let url as URL in walker {
                try Task.checkCancellation()
                if excludes(url) { walker.skipDescendants(); continue }
                try add(url)
            }
            if let failure { throw failure }
        } else {
            for url in try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey],
                                                  options: [.skipsHiddenFiles]) {
                if !excludes(url) { try add(url) }
            }
        }
        try Task.checkCancellation()
        return results.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    // MARK: Import / export

    /// Imports a playlist file, optionally replacing the current list.
    @discardableResult
    public func importPlaylist(from url: URL, replace: Bool = false) throws -> [MediaSource] {
        let entries = try PlaylistCodec.parse(url: url)
        let sources = entries.map(\.source)
        for entry in entries {
            if let duration = entry.duration { knownDurations[entry.source.id] = duration }
        }
        if replace {
            load(sources: sources)
        } else {
            add(contentsOf: sources)
        }
        return sources
    }

    /// Exports the current playlist in the requested (or inferred) format.
    public func exportPlaylist(to url: URL, format: PlaylistFormat? = nil) throws {
        try PlaylistCodec.write(items: items, to: url, format: format)
    }

    public var exportFormats: [PlaylistFormat] { PlaylistFormat.allCases }

    // MARK: Drag and drop

    /// Handles a drag-and-drop of file URLs or a playlist file.
    @discardableResult
    public func handleDrop(_ urls: [URL], afterCurrent: Bool = true) -> Bool {
        guard !urls.isEmpty else { return false }
        var sources: [MediaSource] = []
        for url in urls {
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
                sources.append(contentsOf: folderSources(url, recursive: false))
            } else if PlaylistCodec.isPlaylistFile(url) {
                if let entries = try? PlaylistCodec.parse(url: url) {
                    for entry in entries {
                        if let duration = entry.duration { knownDurations[entry.source.id] = duration }
                        sources.append(entry.source)
                    }
                }
            } else {
                sources.append(MediaSource(url: url))
            }
        }
        guard !sources.isEmpty else { return false }
        if afterCurrent { insertNext(contentsOf: sources) } else { add(contentsOf: sources) }
        return true
    }

    /// Handles a dropped text block containing one URL/path per line
    /// (classic players accept URL lists via clipboard and drag-drop).
    @discardableResult
    public func handleDroppedText(_ text: String, afterCurrent: Bool = true) -> Bool {
        let candidates = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        var sources: [MediaSource] = []
        for line in candidates {
            if let source = PlaylistCodec.makeSource(line, sourceURL: nil) {
                sources.append(source)
            }
        }
        guard !sources.isEmpty else { return false }
        if afterCurrent { insertNext(contentsOf: sources) } else { add(contentsOf: sources) }
        return true
    }

    // MARK: Playback helpers used by AppState

    /// The next item that should play after the current one ends. Returns nil
    /// when the list is exhausted and repeat is off.
    public func itemAfterCurrent() -> MediaSource? {
        next()
    }

    public func prefersRestartOnNext() -> Bool {
        repeatMode == .one
    }
}
