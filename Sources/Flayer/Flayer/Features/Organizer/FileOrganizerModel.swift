import Foundation

// MARK: - Rules

/// What the file organizer form decides without touching a disk or a window: which files it lists, how a plan is made of the
/// checked rows, what is wrong with a plan, how long a preview lasts and what each refusal of the organizer says.
enum FileOrganizerRules {
    /// The most files the list shows; more are cut off and the list says so.
    static let listLimit = 5000
    /// The most files one preview may change (`OrganizerFS.maxBatch`).
    static let batchLimit = OrganizerFS.maxBatch
    /// The most sub-folders the 移到 menu offers.
    static let folderLimit = 400

    // MARK: Listing

    /// A video or a subtitle file of the source, by its path relative to the source's folder.
    struct File: Identifiable, Equatable, Sendable {
        let path: String
        var id: String { path }
        var name: String { (path as NSString).lastPathComponent }
        /// The relative folder the file is in; empty at the top.
        var folder: String { (path as NSString).deletingLastPathComponent }
        var stem: String { (name as NSString).deletingPathExtension }
        var ext: String { (name as NSString).pathExtension }
        var isSubtitle: Bool { FlayerSystemCommandService.subtitleExtensions.contains(ext.lowercased()) }
    }

    struct Listing: Equatable, Sendable {
        var files: [File] = []
        /// The sub-folders the files can be moved to, relative, by name.
        var folders: [String] = []
        /// More than `listLimit` files were found; the rest is not listed.
        var isTruncated = false
        /// The source looks into its sub-folders (a non-recursive source organizes its top level only).
        var allowsFolders = true
        /// The subtitle files that go with each video, by the video's path.
        private(set) var companionsByVideo: [String: [File]] = [:]
        /// The subtitle files that go with a video.
        private(set) var followers: Set<String> = []

        init(files: [File] = [], folders: [String] = [], isTruncated: Bool = false, allowsFolders: Bool = true) {
            self.files = files
            self.folders = folders
            self.isTruncated = isTruncated
            self.allowsFolders = allowsFolders
            indexCompanions()
        }

        /// A subtitle goes with the video of its folder whose name it starts with, followed by a dot (`时轨之门 S01E02.zh.srt` goes with
        /// `时轨之门 S01E02.mkv`); one that fits two videos goes with the one with the longer name.
        private mutating func indexCompanions() {
            var videosByFolder: [String: [File]] = [:]
            for file in files where !file.isSubtitle { videosByFolder[file.folder, default: []].append(file) }
            for key in videosByFolder.keys { videosByFolder[key]?.sort { $0.stem.count > $1.stem.count } }
            for subtitle in files where subtitle.isSubtitle {
                let name = subtitle.name
                guard let owner = videosByFolder[subtitle.folder]?.first(where: { !$0.stem.isEmpty && name.hasPrefix($0.stem + ".") }) else { continue }
                companionsByVideo[owner.path, default: []].append(subtitle)
                followers.insert(subtitle.path)
            }
        }

        func companions(of video: File) -> [File] { companionsByVideo[video.path] ?? [] }
    }

    static func isOrganizable(extension ext: String) -> Bool {
        let lowered = ext.lowercased()
        return PlaylistStore.mediaExtensions.contains(lowered) || FlayerSystemCommandService.subtitleExtensions.contains(lowered)
    }

    /// Walks the folder of the source and lists what the organizer can change: regular video and subtitle files, never hidden items,
    /// packages, aliases, links or the quarantine folder. Slow on a big disk: call it off the main thread.
    nonisolated static func listing(root: URL, recursive: Bool, fileManager: FileManager = .default) -> Listing {
        let base = root.standardizedFileURL.path
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isPackageKey, .isSymbolicLinkKey, .isAliasFileKey]
        guard let walker = fileManager.enumerator(at: root.standardizedFileURL, includingPropertiesForKeys: keys,
                                                  options: [.skipsHiddenFiles, .skipsPackageDescendants]) else {
            return Listing(allowsFolders: recursive)
        }
        var files: [File] = [], folders: [String] = []
        var truncated = false
        for case let url as URL in walker {
            let full = url.standardizedFileURL.path
            guard full.hasPrefix(base + "/") else { continue }
            let relative = String(full.dropFirst(base.count + 1))
            let name = url.lastPathComponent
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            if values.isSymbolicLink == true || values.isAliasFile == true { continue }
            if values.isDirectory == true {
                if name == OrganizerFS.trash || values.isPackage == true { walker.skipDescendants(); continue }
                if !recursive { walker.skipDescendants(); continue }
                if folders.count < folderLimit { folders.append(relative) }
                continue
            }
            guard values.isRegularFile == true, isOrganizable(extension: (name as NSString).pathExtension) else { continue }
            if files.count >= listLimit { truncated = true; break }
            files.append(File(path: relative))
        }
        files.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        folders.sort { $0.localizedStandardCompare($1) == .orderedAscending }
        return Listing(files: files, folders: folders, isTruncated: truncated, allowsFolders: recursive)
    }

    // MARK: Plan

    enum Destination: Equatable {
        /// Only rename: every file stays in its own folder.
        case original
        case folder(String)
        case newFolder(String)

        func folder(for file: File) -> String {
            switch self {
            case .original: return file.folder
            case .folder(let path): return path
            case .newFolder(let name): return name.trimmingCharacters(in: .whitespaces)
            }
        }
    }

    /// One change the plan asks of the organizer.
    struct Planned: Equatable, Sendable {
        let from: String
        /// Nil: the file goes to the quarantine.
        let to: String?
        /// The video this subtitle follows, when it changes only because the video does.
        let followsVideo: String?
    }

    static func join(_ folder: String, _ name: String) -> String { folder.isEmpty ? name : folder + "/" + name }

    /// The rows of the list: every video, and every subtitle that does not follow a video (all of them while the subtitles do not follow).
    static func rows(of listing: Listing, followsSubtitles: Bool) -> [File] {
        guard followsSubtitles else { return listing.files }
        return listing.files.filter { !listing.followers.contains($0.path) }
    }

    /// The name a subtitle that follows `video` gets when the video is renamed to `newStem`: the new name and what comes after the old one.
    static func renamedCompanion(_ subtitle: File, video: File, newStem: String) -> String {
        newStem.trimmingCharacters(in: .whitespaces) + String(subtitle.name.dropFirst(video.stem.count))
    }

    /// The renaming and moving of the checked rows. `stems` holds the new names (without the extension) the person typed; a row with
    /// no entry keeps its name. Rows that would change nothing are left out.
    static func plan(listing: Listing, checked: Set<String>, stems: [String: String], destination: Destination, followsSubtitles: Bool) -> [Planned] {
        var result: [Planned] = []
        for row in rows(of: listing, followsSubtitles: followsSubtitles) where checked.contains(row.path) {
            let stem = (stems[row.path] ?? row.stem).trimmingCharacters(in: .whitespaces)
            let folder = destination.folder(for: row)
            let target = join(folder, row.ext.isEmpty ? stem : stem + "." + row.ext)
            guard target != row.path else { continue }
            result.append(Planned(from: row.path, to: target, followsVideo: nil))
            guard followsSubtitles else { continue }
            for subtitle in listing.companions(of: row) {
                let to = join(folder, renamedCompanion(subtitle, video: row, newStem: stem))
                if to != subtitle.path { result.append(Planned(from: subtitle.path, to: to, followsVideo: row.path)) }
            }
        }
        return result
    }

    /// What the quarantine takes: the checked rows and the subtitles that follow them.
    static func quarantinePlan(listing: Listing, checked: Set<String>, followsSubtitles: Bool) -> [Planned] {
        var result: [Planned] = []
        for row in rows(of: listing, followsSubtitles: followsSubtitles) where checked.contains(row.path) {
            result.append(Planned(from: row.path, to: nil, followsVideo: nil))
            guard followsSubtitles else { continue }
            for subtitle in listing.companions(of: row) { result.append(Planned(from: subtitle.path, to: nil, followsVideo: row.path)) }
        }
        return result
    }

    // MARK: Validation

    enum Problem: Equatable {
        case emptyName, illegalCharacter, leadingDot
        case duplicateTargets(Int)
        case tooManyFiles

        var text: String {
            switch self {
            case .emptyName: return FL("名称不能为空")
            case .illegalCharacter: return FL("名称里不能有“/”或“:”")
            case .leadingDot: return FL("名称不能以“.”开头")
            case .duplicateTargets(let count): return FL("有 \(count) 个文件会得到同一个名称")
            case .tooManyFiles: return FL("一次最多整理 128 个文件")
            }
        }
    }

    /// The first thing that is wrong with a name, if anything.
    static func problem(inName name: String) -> Problem? {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return .emptyName }
        if trimmed.contains("/") || trimmed.contains(":") { return .illegalCharacter }
        if trimmed.hasPrefix(".") { return .leadingDot }
        return nil
    }

    /// The first thing that is wrong with the names and the plan, in the order the form shows them: an empty name, a character a name
    /// cannot have, a leading dot, two files with one target, more files than a preview takes. `names` are the new names of the checked
    /// rows (and the name of a new folder).
    static func firstProblem(names: [String], plan: [Planned]) -> Problem? {
        let found = names.map(problem(inName:))
        for kind in [Problem.emptyName, .illegalCharacter, .leadingDot] where found.contains(kind) { return kind }
        let duplicated = duplicateCount(plan)
        if duplicated > 0 { return .duplicateTargets(duplicated) }
        if plan.count > batchLimit { return .tooManyFiles }
        return nil
    }

    /// How many files of the plan share a target with another one (the comparison ignores case and the form of accents: the disks
    /// the organizer works on do too).
    static func duplicateCount(_ plan: [Planned]) -> Int {
        var counts: [String: Int] = [:]
        for item in plan { if let to = item.to { counts[key(to), default: 0] += 1 } }
        return counts.values.filter { $0 > 1 }.reduce(0, +)
    }

    private static func key(_ path: String) -> String { path.precomposedStringWithCanonicalMapping.lowercased() }

    /// Count-neutral in every interface language, including a single new folder.
    static func newFoldersText(_ count: Int) -> String { FL("待新建文件夹：\(count)") }

    // MARK: Time

    /// How long a preview is good for, as the preview page says it. The backend's own clock decides; this is only for the text.
    static func validityText(secondsLeft: TimeInterval) -> String {
        if secondsLeft >= 60 { return FL("\(Int((secondsLeft / 60).rounded(.up))) 分钟内有效") }
        return FL("不到 1 分钟内有效")
    }

    // MARK: Refusals

    enum Context { case check, preview, execute, undo }

    /// What a refusal of the organizer says, in words that name no path and no case of the enumeration.
    static func message(for failure: LocalFileOrganizer.Failure, context: Context) -> String {
        switch failure {
        case .unauthorized: return FL("这些文件不在可以整理的范围内。只能整理这个来源里的视频和字幕文件。")
        case .unsafeRoot: return FL("这个位置不能整理。iCloud 云盘、网盘同步文件夹和系统位置都不支持。")
        case .unsafePath: return FL("名称或路径不符合要求，请换一个名称。")
        case .notFound: return FL("找不到其中的文件或文件夹，可能已被移动或删除。")
        case .notWritable: return FL("没有写入这个文件夹的权限，或磁盘是只读的。")
        case .unsupportedFilesystem: return FL("只能整理本机 APFS 或 Mac OS 扩展格式磁盘上的文件夹。")
        case .notRegularFile: return FL("其中有不是普通文件的项目，比如替身或文件夹。")
        case .destinationExists: return FL("目标位置已有同名文件。")
        case .ambiguousPlan: return FL("计划里有重复的文件或重名的目标。")
        case .changed:
            return context == .undo ? FL("有文件在整理后被改动或移走，无法整批撤回。没有改动任何文件。")
                                    : FL("文件在预览后被改动了。为安全起见已停止，没有改动任何文件。")
        case .untrustedStorage: return FL("整理用的隐藏文件夹权限不对，为安全起见已停止。")
        case .invalidConfirmation: return FL("这次预览已经用过或已失效，请重新预览。")
        case .expired: return FL("预览已过期，请重新预览。")
        case .tooManyPlans: return FL("打开的预览太多了，请关闭其他整理窗口后重试。")
        case .wrongState: return FL("这次整理现在不能撤回。")
        case .journalInvalid: return FL("整理记录无法读取。")
        case .recoveryRequired: return FL("整理在中途停止了。请在“整理记录”里点“继续处理”。")
        case .indexPending: return FL("文件已整理好，但记录还没更新。请在“整理记录”里点“继续处理”。")
        case .indexConflict: return FL("媒体库正被其他操作修改，请关闭整理窗口后重试。")
        case .io(let code): return FL("读写文件时出错（错误代码 \(code)）。")
        }
    }

    /// The text of any error the form meets: the organizer's own refusals by `message(for:context:)`, other typed errors by their
    /// description, anything else by the plain sentence.
    static func message(for error: Error, context: Context) -> String {
        if let failure = error as? LocalFileOrganizer.Failure { return message(for: failure, context: context) }
        if let described = (error as? LocalizedError)?.errorDescription, !described.isEmpty { return described }
        return FL("无法读取这个文件夹")
    }

    /// Whether the row 整理文件… of the source list exists: the cinema and the file organizer are on (and the master switch above them),
    /// and the source is a local folder or a removable volume that is online.
    static func isOffered(for source: CinemaSource, preferences: FlayerPreferences) -> Bool {
        preferences.allowsLocal(.cinema) && preferences.allowsLocal(.fileOrganizer)
            && (source.kind == .localFolder || source.kind == .removableVolume) && source.isOnline
    }

    /// Phases a record has when the process stopped before it was done.
    static func isUnfinished(_ phase: LocalFileOrganizer.Phase) -> Bool {
        switch phase {
        case .applying, .undoing, .indexingApply, .indexingUndo: return true
        case .applied, .undone: return false
        }
    }

    /// The text of the notice on the cinema page.
    static func unfinishedNotice(count: Int) -> String? {
        switch count {
        case ..<1: return nil
        case 1: return FL("有一次整理没有完成")
        default: return FL("有 \(count) 次整理没有完成")
        }
    }
}

// MARK: - Model

/// What the form needs from the library and the cinema, so that a test or a picture can do without them.
struct FileOrganizerServices {
    struct Opened {
        let organizer: LocalFileOrganizer
        let root: URL
        let recursive: Bool
    }

    /// Opens an organizer for the source; a preview alone must not register a new folder.
    var open: @MainActor () async throws -> Opened
    /// Lists the organizable files of a folder.
    var listFiles: @Sendable (URL, Bool) async -> FileOrganizerRules.Listing = { root, recursive in
        await Task.detached(priority: .userInitiated) { FileOrganizerRules.listing(root: root, recursive: recursive) }.value
    }
    /// The cinema looks at the source again (not awaited).
    var rescan: @MainActor () -> Void = {}
    var now: @MainActor () -> Date = { Date() }
    /// How long a preview is good for.
    var previewLifetime: TimeInterval = LocalFileOrganizer.ttl

    /// Nothing is read or written: for pictures.
    static var inert: FileOrganizerServices {
        FileOrganizerServices(open: { throw LocalFileOrganizer.Failure.unauthorized })
    }
}

/// The state of the file organizer form: one page at a time, one organizer from the preview to the execution.
@MainActor
final class FileOrganizerModel: ObservableObject {
    enum Mode: Equatable { case move, quarantine }
    enum Tab: Hashable { case plan, history }
    enum Work: Equatable { case executing(Int), undoing, recovering }

    /// The page the form is on (the tab chooses between the plan pages and the history).
    enum Page: Equatable {
        case checking
        case blocked(title: String, message: String?)
        case files
        case preview
        case working(Work)
        case result
    }

    enum ListingState: Equatable {
        case loading
        case loaded(FileOrganizerRules.Listing)
        case failed(String)
    }

    enum DestinationChoice: Hashable { case original, folder(String), newFolder }

    struct PreviewRow: Equatable, Identifiable {
        let from: String
        let to: String?
        let isInNewFolder: Bool
        var id: String { from }
    }

    struct PreviewState: Equatable {
        let id: UUID
        let action: LocalFileOrganizer.Action
        let rows: [PreviewRow]
        let missingParents: [String]
        let deadline: Date
        var isExpired = false
    }

    /// How a run ended, for the result page.
    struct Outcome: Equatable {
        enum Kind { case success, failure }
        var kind: Kind
        var title: String
        var message: String?
        /// The record that 撤回 takes back (after a successful run).
        var undoable: UUID?
        /// The run left a half state: 继续处理 resolves it.
        var recover: UUID?
        /// 返回修改 is offered: nothing was changed.
        var canEdit = false
        /// 移到可恢复的隔离区… is offered.
        var canQuarantine = false
    }

    struct HistoryRow: Identifiable, Equatable {
        let id: UUID
        let date: Date
        let action: LocalFileOrganizer.Action
        let phase: LocalFileOrganizer.Phase
        let entries: [PreviewRow]
        let inQuarantine: Bool

        var dateText: String { FlayerFileFacts.date(date) }
        var count: Int { entries.count }
        var isUnfinished: Bool { FileOrganizerRules.isUnfinished(phase) }
        var isUndone: Bool { phase == .undone }
        var canUndo: Bool { phase == .applied }
    }

    enum HistoryState: Equatable {
        case loading
        case loaded([HistoryRow])
        case failed(String)
    }

    let source: CinemaSource
    private let services: FileOrganizerServices
    /// Ends the form (set by the presenter).
    var onFinish: () -> Void

    @Published private(set) var page: Page = .checking
    @Published private(set) var tab: Tab
    @Published private(set) var mode: Mode = .move { didSet { refreshPlan() } }
    @Published private(set) var listing: ListingState = .loading { didSet { refreshPlan() } }
    @Published var filter = ""
    @Published var followsSubtitles = true { didSet { refreshPlan() } }
    @Published private(set) var checked: Set<String> = [] { didSet { refreshPlan() } }
    @Published private(set) var stems: [String: String] = [:] { didSet { refreshPlan() } }
    @Published private(set) var destination: DestinationChoice = .original { didSet { refreshPlan() } }
    @Published var newFolderName = "" { didSet { refreshPlan() } }
    /// What the preview would ask the organizer for (kept up to date as the checks and names change).
    @Published private(set) var plan: [FileOrganizerRules.Planned] = []
    @Published private(set) var problem: FileOrganizerRules.Problem?
    @Published private(set) var checkedRows: [FileOrganizerRules.File] = []
    private var invalidPaths: Set<String> = []
    @Published private(set) var isPreviewing = false
    @Published private(set) var requestMessage: String?
    @Published private(set) var preview: PreviewState?
    @Published private(set) var outcome: Outcome?
    @Published private(set) var history: HistoryState = .loading
    @Published private(set) var busyReceipt: UUID?
    @Published private(set) var busyIsRecover = false
    @Published private(set) var rowMessages: [UUID: String] = [:]
    @Published var expanded: Set<UUID> = []
    @Published private(set) var focusReceipt: UUID?
    /// The skeleton bars are drawn (they wait 0.6 seconds, so that a quick answer does not flash them).
    @Published private(set) var skeletonVisible = false
    @Published private(set) var announcement: String?

    private(set) var organizer: LocalFileOrganizer?
    private var root: URL?
    private var recursive = true
    private var quarantineIDs: Set<UUID>?
    private var closeWhenIdle = false
    private var isClosed = false
    private var skeletonTask: Task<Void, Never>?
    private var expiryTask: Task<Void, Never>?

    init(source: CinemaSource, services: FileOrganizerServices, startOn: FileOrganizerDialog.StartPage = .plan, finish: @escaping () -> Void = {}) {
        self.source = source
        self.services = services
        self.onFinish = finish
        self.tab = startOn == .history ? .history : .plan
    }

    // MARK: Opening

    /// The first page: finds the folder, takes the organizer, lists the files.
    func start() async {
        page = .checking
        scheduleSkeleton()
        do {
            let opened = try await services.open()
            organizer = opened.organizer
            root = opened.root
            recursive = opened.recursive
        } catch {
            skeletonTask?.cancel()
            let isRefusal = error is LocalFileOrganizer.Failure
            page = .blocked(title: isRefusal ? FL("这个文件夹不能整理") : FL("无法读取这个文件夹"),
                            message: isRefusal ? FileOrganizerRules.message(for: error, context: .check)
                                               : (error as? LocalizedError)?.errorDescription)
            return
        }
        page = .files
        if tab == .history { await loadHistory() }
        await loadListing()
    }

    func loadListing() async {
        guard let root else { return }
        listing = .loading
        scheduleSkeleton()
        let found = await services.listFiles(root, recursive)
        listing = .loaded(found)
        checked = checked.filter { path in found.files.contains { $0.path == path } }
    }

    private func scheduleSkeleton() {
        skeletonVisible = false
        skeletonTask?.cancel()
        skeletonTask = Task { [weak self] in
            try? await Task.sleep(for: DriveListingPhase.skeletonDelay)
            guard !Task.isCancelled, let self else { return }
            let waiting: Bool
            if case .loading = listing { waiting = true } else if case .loading = history { waiting = true } else { waiting = page == .checking }
            if waiting { skeletonVisible = true }
        }
    }

    // MARK: Plan page

    var loadedListing: FileOrganizerRules.Listing {
        if case .loaded(let found) = listing { return found }
        return FileOrganizerRules.Listing()
    }

    var files: [FileOrganizerRules.File] { loadedListing.files }

    var folders: [String] {
        if case .loaded(let found) = listing, found.allowsFolders { return found.folders }
        return []
    }

    var allowsFolders: Bool {
        if case .loaded(let found) = listing { return found.allowsFolders }
        return false
    }

    var isListTruncated: Bool {
        if case .loaded(let found) = listing { return found.isTruncated }
        return false
    }

    /// The rows of the list: the files that carry a checkbox, narrowed by the filter.
    var rows: [FileOrganizerRules.File] {
        let all = FileOrganizerRules.rows(of: loadedListing, followsSubtitles: followsSubtitles)
        let needle = filter.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return all }
        return all.filter { $0.path.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }

    /// Whether the filter hides every row of a list that has some.
    var filterMatchesNothing: Bool { rows.isEmpty && !files.isEmpty }

    /// The subtitles that follow `row`, for the lines under it.
    func companions(of row: FileOrganizerRules.File) -> [FileOrganizerRules.File] {
        followsSubtitles ? loadedListing.companions(of: row) : []
    }

    /// The new name the row shows: what was typed, or the name it has.
    func stem(of row: FileOrganizerRules.File) -> String { stems[row.path] ?? row.stem }

    func isChecked(_ row: FileOrganizerRules.File) -> Bool { checked.contains(row.path) }

    var checkedCount: Int { checkedRows.count }

    /// No further row may be checked: the preview takes at most 128 files.
    var isAtLimit: Bool { checkedCount >= FileOrganizerRules.batchLimit }

    func canCheck(_ row: FileOrganizerRules.File) -> Bool { isChecked(row) || !isAtLimit }

    func setChecked(_ row: FileOrganizerRules.File, _ on: Bool) {
        if on { guard canCheck(row) else { return }; checked.insert(row.path) } else { checked.remove(row.path) }
        requestMessage = nil
    }

    func setStem(_ text: String, for row: FileOrganizerRules.File) {
        stems[row.path] = text
        requestMessage = nil
    }

    /// Checks the first rows of the filtered list, as many as one preview takes.
    func checkAllShown() {
        var next = checked
        var count = checkedCount
        for row in rows where !next.contains(row.path) && count < FileOrganizerRules.batchLimit { next.insert(row.path); count += 1 }
        checked = next
    }

    func setDestination(_ choice: DestinationChoice) {
        destination = choice
        requestMessage = nil
    }

    var plannedDestination: FileOrganizerRules.Destination {
        switch destination {
        case .original: return .original
        case .folder(let path): return .folder(path)
        case .newFolder: return .newFolder(newFolderName)
        }
    }

    /// The files the plan changes, subtitles that follow included.
    var willChangeCount: Int { plan.count }

    /// Makes the plan, the first problem and the marked rows again from the checks and names.
    private func refreshPlan() {
        let found = loadedListing
        let rowsNow = FileOrganizerRules.rows(of: found, followsSubtitles: followsSubtitles).filter { checked.contains($0.path) }
        checkedRows = rowsNow
        let set = Set(rowsNow.map(\.path))
        var names: [String] = []
        var invalid: Set<String> = []
        switch mode {
        case .move:
            plan = FileOrganizerRules.plan(listing: found, checked: set, stems: stems, destination: plannedDestination, followsSubtitles: followsSubtitles)
            for row in rowsNow {
                let name = stems[row.path] ?? row.stem
                names.append(name)
                if FileOrganizerRules.problem(inName: name) != nil { invalid.insert(row.path) }
            }
            if destination == .newFolder { names.append(newFolderName) }
            var byTarget: [String: [FileOrganizerRules.Planned]] = [:]
            for item in plan { if let to = item.to { byTarget[to.precomposedStringWithCanonicalMapping.lowercased(), default: []].append(item) } }
            for group in byTarget.values where group.count > 1 {
                for item in group { invalid.insert(item.followsVideo ?? item.from) }
            }
        case .quarantine:
            plan = FileOrganizerRules.quarantinePlan(listing: found, checked: set, followsSubtitles: followsSubtitles)
        }
        invalidPaths = invalid
        problem = FileOrganizerRules.firstProblem(names: names, plan: plan)
    }

    /// The row whose name field is marked: its name is wrong, or it shares a target with another file.
    func isInvalid(_ row: FileOrganizerRules.File) -> Bool { invalidPaths.contains(row.path) }

    var canPreview: Bool {
        guard page == .files, !isPreviewing else { return false }
        return (1...FileOrganizerRules.batchLimit).contains(willChangeCount) && problem == nil
    }

    var checkedLine: String { FL("已选 \(checkedCount) 个文件，最多 128 个") }
    var changeLine: String { FL("将改动 \(willChangeCount) 个文件") }

    /// Switches between moving and the quarantine (the quarantine page is opened from a result).
    func enterQuarantineMode() {
        mode = .quarantine
        checked = []
        outcome = nil
        requestMessage = nil
        page = .files
        tab = .plan
    }

    func leaveQuarantineMode() { mode = .move }

    // MARK: Preview

    func requestPreview() async {
        guard let organizer, !isPreviewing else { return }
        let items = plan
        guard !items.isEmpty, items.count <= FileOrganizerRules.batchLimit, problem == nil || page == .preview else { return }
        isPreviewing = true
        requestMessage = nil
        if let old = preview { await organizer.cancel(old.id) }
        defer { isPreviewing = false }
        do {
            let made: LocalFileOrganizer.Preview
            switch mode {
            case .move:
                let moves = items.compactMap { item in item.to.map { LocalFileOrganizer.Move(from: item.from, to: $0) } }
                if destination == .newFolder { made = try await organizer.previewMoves(moves, createMissingParents: true) }
                else { made = try await organizer.previewMoves(moves) }
            case .quarantine:
                made = try await organizer.previewTrash(items.map(\.from))
            }
            if isClosed {
                await organizer.cancel(made.id)
                return
            }
            let missing = made.missingParents
            let rows = made.entries.map { entry in
                PreviewRow(from: entry.from, to: entry.to, isInNewFolder: entry.to.map { Self.isInside($0, anyOf: missing) } ?? false)
            }
            preview = PreviewState(id: made.id, action: made.action, rows: rows, missingParents: missing,
                                   deadline: services.now().addingTimeInterval(services.previewLifetime))
            page = .preview
            scheduleExpiry()
        } catch {
            requestMessage = FileOrganizerRules.message(for: error, context: .preview)
        }
    }

    private static func isInside(_ path: String, anyOf parents: [String]) -> Bool {
        let folder = (path as NSString).deletingLastPathComponent
        return parents.contains { folder == $0 || folder.hasPrefix($0 + "/") }
    }

    /// Seconds the preview is still good for, by the form's own count.
    func secondsLeft(now: Date) -> TimeInterval { preview.map { $0.deadline.timeIntervalSince(now) } ?? 0 }

    func validityText(now: Date) -> String { FileOrganizerRules.validityText(secondsLeft: secondsLeft(now: now)) }

    /// Marks the preview expired once its time is up (the backend decides in the end; a refusal at confirmation does the same).
    func refreshExpiry(now: Date) {
        guard var current = preview, !current.isExpired, now >= current.deadline else { return }
        current.isExpired = true
        preview = current
        announcement = FileOrganizerRules.message(for: .expired, context: .preview)
    }

    private func scheduleExpiry() {
        expiryTask?.cancel()
        guard let deadline = preview?.deadline else { return }
        let wait = max(deadline.timeIntervalSince(services.now()), 0)
        expiryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled, let self else { return }
            refreshExpiry(now: services.now())
        }
    }

    /// 返回修改: the preview is dropped and the checks stay.
    func backToEdit() async {
        expiryTask?.cancel()
        if let old = preview, let organizer { await organizer.cancel(old.id) }
        preview = nil
        outcome = nil
        page = .files
    }

    // MARK: Execute

    private func refreshAfterRun() async {
        services.rescan()
        await loadListing()
    }

    func execute() async {
        guard page == .preview, !isWorking, !isClosed, let organizer, let current = preview, !current.isExpired else { return }
        let count = current.rows.count
        expiryTask?.cancel()
        page = .working(.executing(count))
        do {
            let ticket = current.action == .trash ? try await organizer.confirmTrash(current.id) : try await organizer.confirmMoves(current.id)
            let receipt = try await organizer.execute(ticket)
            preview = nil
            let isMove = receipt.action == .move
            outcome = Outcome(kind: .success,
                              title: isMove ? FL("已整理 \(receipt.entries.count) 个文件") : FL("已移到隔离区：\(receipt.entries.count) 个文件"),
                              message: FL("影院会重新扫描这个来源。"), undoable: receipt.id, canQuarantine: isMove)
            announcement = outcome?.title
            await refreshAfterRun()
            page = .result
            if isMove { mode = .move }
            await refreshHistoryQuietly()
        } catch let failure as LocalFileOrganizer.Failure {
            switch failure {
            case .expired, .invalidConfirmation:
                var stale = current
                stale.isExpired = true
                preview = stale
                page = .preview
                announcement = FileOrganizerRules.message(for: .expired, context: .preview)
            case .recoveryRequired(let id):
                preview = nil
                outcome = Outcome(kind: .failure, title: FL("整理在中途停止了"),
                                  message: FL("有些文件已经移动，有些还没有。点“继续处理”，Flayer 会把能安全退回的文件退回原处。"), recover: id)
                page = .result
            case .indexPending(let id):
                preview = nil
                outcome = Outcome(kind: .failure, title: FL("文件已整理好，记录还没更新"),
                                  message: FL("文件都在新位置了，但影院和播放记录还没跟上。点“继续处理”补上记录。"), recover: id)
                page = .result
            default:
                preview = nil
                outcome = Outcome(kind: .failure, title: FL("没有整理任何文件"), message: FileOrganizerRules.message(for: failure, context: .execute), canEdit: true)
                page = .result
            }
        } catch {
            preview = nil
            outcome = Outcome(kind: .failure, title: FL("没有整理任何文件"), message: FileOrganizerRules.message(for: error, context: .execute), canEdit: true)
            page = .result
        }
        closeIfAsked()
    }

    /// 撤回 on the result page.
    func undoResult() async {
        guard let id = outcome?.undoable else { return }
        await undoRun(id)
    }

    /// 继续处理 on the result page.
    func recoverResult() async {
        guard let id = outcome?.recover else { return }
        await recoverRun(id, onResultPage: true)
    }

    private func undoRun(_ id: UUID) async {
        guard !isWorking, !isClosed, let organizer else { return }
        page = .working(.undoing)
        do {
            let receipt = try await organizer.undo(id)
            outcome = Outcome(kind: .success, title: FL("已撤回"), message: FL("\(receipt.entries.count) 个文件已回到整理前的位置。"))
            announcement = outcome?.title
            await refreshAfterRun()
            await refreshHistoryQuietly()
        } catch let failure as LocalFileOrganizer.Failure {
            if case .recoveryRequired(let again) = failure {
                outcome = Outcome(kind: .failure, title: FL("整理在中途停止了"), message: FileOrganizerRules.message(for: failure, context: .undo), recover: again)
            } else {
                outcome = Outcome(kind: .failure, title: FL("无法撤回"), message: FileOrganizerRules.message(for: failure, context: .undo))
            }
        } catch {
            outcome = Outcome(kind: .failure, title: FL("无法撤回"), message: FileOrganizerRules.message(for: error, context: .undo))
        }
        page = .result
        closeIfAsked()
    }

    private func recoverRun(_ id: UUID, onResultPage: Bool) async {
        guard !isWorking, !isClosed, let organizer else { return }
        page = .working(.recovering)
        do {
            let receipt = try await organizer.recover(id)
            let message = receipt.phase == .undone ? FL("这次整理已恢复到整理前。") : FL("这次整理已完成。")
            outcome = Outcome(kind: .success, title: receipt.phase == .undone ? FL("已撤回") : FL("已整理 \(receipt.entries.count) 个文件"), message: message)
            announcement = message
            await refreshAfterRun()
            await refreshHistoryQuietly()
        } catch let failure as LocalFileOrganizer.Failure {
            switch failure {
            case .recoveryRequired(let again):
                outcome = Outcome(kind: .failure, title: FL("整理在中途停止了"),
                                  message: FL("有些文件已经移动，有些还没有。点“继续处理”，Flayer 会把能安全退回的文件退回原处。"), recover: again)
            case .indexPending(let again):
                outcome = Outcome(kind: .failure, title: FL("文件已整理好，记录还没更新"),
                                  message: FL("文件都在新位置了，但影院和播放记录还没跟上。点“继续处理”补上记录。"), recover: again)
            default:
                // Continuing that fails again shows the failure table again (spec 1.3): nothing was organized, the text of the run's context.
                outcome = Outcome(kind: .failure, title: FL("没有整理任何文件"), message: FileOrganizerRules.message(for: failure, context: .execute))
            }
        } catch {
            outcome = Outcome(kind: .failure, title: FL("没有整理任何文件"), message: FileOrganizerRules.message(for: error, context: .execute))
        }
        page = .result
        closeIfAsked()
    }

    // MARK: History

    func showTab(_ next: Tab) async {
        guard next != tab else { return }
        if next == .history, page == .preview { await backToEdit() }
        tab = next
        if next == .history { await loadHistory() }
    }

    func loadHistory() async {
        guard let organizer else { return }
        if case .loaded = history {} else { history = .loading }
        scheduleSkeleton()
        do {
            let receipts = try await organizer.history()
            quarantineIDs = (try? await organizer.quarantineItems()).map { Set($0.map(\.transactionID)) }
            history = .loaded(receipts.map(historyRow))
            if focusReceipt == nil, let first = receipts.first(where: { FileOrganizerRules.isUnfinished($0.phase) }) {
                focusReceipt = first.id
                expanded.insert(first.id)
            }
        } catch {
            history = .failed(FileOrganizerRules.message(for: error, context: .check))
        }
    }

    private func refreshHistoryQuietly() async {
        guard organizer != nil else { return }
        await loadHistory()
    }

    private func historyRow(_ receipt: LocalFileOrganizer.Receipt) -> HistoryRow {
        let inQuarantine = receipt.action == .trash && receipt.phase == .applied && (quarantineIDs?.contains(receipt.id) ?? true)
        return HistoryRow(id: receipt.id, date: receipt.created, action: receipt.action, phase: receipt.phase,
                          entries: receipt.entries.map { PreviewRow(from: $0.from, to: $0.to, isInNewFolder: false) }, inQuarantine: inQuarantine)
    }

    /// 撤回 on a row of the history.
    func undoRow(_ id: UUID) async {
        guard let organizer, busyReceipt == nil else { return }
        busyReceipt = id
        busyIsRecover = false
        rowMessages[id] = nil
        do {
            _ = try await organizer.undo(id)
            await refreshAfterRun()
        } catch {
            rowMessages[id] = FileOrganizerRules.message(for: error, context: .undo)
        }
        busyReceipt = nil
        await loadHistory()
        closeIfAsked()
    }

    /// 继续处理 on a row of the history.
    func recoverRow(_ id: UUID) async {
        guard let organizer, busyReceipt == nil else { return }
        busyReceipt = id
        busyIsRecover = true
        rowMessages[id] = nil
        do {
            _ = try await organizer.recover(id)
            await refreshAfterRun()
        } catch {
            rowMessages[id] = FileOrganizerRules.message(for: error, context: .undo)
        }
        busyReceipt = nil
        await loadHistory()
        closeIfAsked()
    }

    func toggleExpanded(_ id: UUID) {
        if expanded.contains(id) { expanded.remove(id) } else { expanded.insert(id) }
    }

    // MARK: Ending

    /// Whether a write is running: the form may not end then.
    var isWorking: Bool {
        if case .working = page { return true }
        return busyReceipt != nil
    }

    /// The form ends: an open preview is given back first.
    func close() async {
        guard !isClosed else { return }
        guard !isWorking else { closeWhenIdle = true; return }
        isClosed = true
        skeletonTask?.cancel()
        expiryTask?.cancel()
        if let old = preview, let organizer { await organizer.cancel(old.id) }
        preview = nil
        onFinish()
    }

    /// The switch of the file organizer (or of the cinema) went off: the form ends, after the write that is running.
    func switchedOff() async { await close() }

    private func closeIfAsked() {
        guard closeWhenIdle, !isWorking else { return }
        closeWhenIdle = false
        Task { await close() }
    }

    func clearAnnouncement() { announcement = nil }

    // MARK: Snapshots

    /// Snapshots only: puts the form on a page without running anything.
    func seed(page: Page, tab: Tab = .plan, mode: Mode = .move, listing: ListingState? = nil, checked: Set<String> = [], stems: [String: String] = [:],
              destination: DestinationChoice = .original, newFolderName: String = "", preview: PreviewState? = nil, outcome: Outcome? = nil,
              history: HistoryState? = nil, expanded: Set<UUID> = [], focus: UUID? = nil, skeleton: Bool = false, filter: String = "",
              requestMessage: String? = nil) {
        self.page = page
        self.tab = tab
        self.mode = mode
        if let listing { self.listing = listing }
        self.checked = checked
        self.stems = stems
        self.destination = destination
        self.newFolderName = newFolderName
        self.preview = preview
        self.outcome = outcome
        if let history { self.history = history }
        self.expanded = expanded
        self.focusReceipt = focus
        self.skeletonVisible = skeleton
        self.filter = filter
        self.requestMessage = requestMessage
    }
}

// MARK: - Fixture

/// The states of the form for pictures and tests: one source of the cinema with six files, nothing read from a disk.
@MainActor
enum FileOrganizerFixture {
    static let source = CinemaSource(id: "fixture-organizer-source", kind: .localFolder, name: "雾港的回声", path: "/Volumes/Media/雾港的回声") // l10n-ignore

    static let files: [FileOrganizerRules.File] = [
        .init(path: "第一季/时轨之门 S01E01.mkv"), // l10n-ignore
        .init(path: "第一季/时轨之门 S01E02.mkv"), // l10n-ignore
        .init(path: "第一季/时轨之门 S01E02.zh.srt"), // l10n-ignore
        .init(path: "星环战记 1.mp4"), // l10n-ignore
        .init(path: "星环战记 预告.mp4"), // l10n-ignore
        .init(path: "晴空物语 第3集.mkv"), // l10n-ignore
    ]

    static var listing: FileOrganizerRules.Listing {
        FileOrganizerRules.Listing(files: files, folders: ["第一季", "星环战记"]) // l10n-ignore
    }

    private static let firstReceipt = UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!
    private static let secondReceipt = UUID(uuidString: "00000000-0000-0000-0000-0000000000A2")!
    private static let thirdReceipt = UUID(uuidString: "00000000-0000-0000-0000-0000000000A3")!
    private static let fourthReceipt = UUID(uuidString: "00000000-0000-0000-0000-0000000000A4")!

    private static func fresh(startOn: FileOrganizerDialog.StartPage = .plan) -> FileOrganizerModel {
        FileOrganizerModel(source: source, services: .inert, startOn: startOn)
    }

    /// The two rows of the sample plan: an episode with a subtitle that follows it, and a video of another series.
    private static let renamedChecked: Set<String> = ["第一季/时轨之门 S01E02.mkv", "星环战记 1.mp4"] // l10n-ignore
    private static let renamedStems: [String: String] = ["第一季/时轨之门 S01E02.mkv": "时轨之门 第2集", "星环战记 1.mp4": "星环战记 第1集"] // l10n-ignore

    static func checking() -> FileOrganizerModel {
        let model = fresh()
        model.seed(page: .checking, skeleton: true)
        return model
    }

    static func ineligible() -> FileOrganizerModel {
        let model = fresh()
        model.seed(page: .blocked(title: FL("这个文件夹不能整理"), message: FileOrganizerRules.message(for: .unsupportedFilesystem, context: .check)))
        return model
    }

    static func plan() -> FileOrganizerModel {
        let model = fresh()
        model.seed(page: .files, listing: .loaded(listing), checked: renamedChecked, stems: renamedStems)
        return model
    }

    /// An empty name and two files that would get one name.
    static func planInvalid() -> FileOrganizerModel {
        let model = fresh()
        model.seed(page: .files, listing: .loaded(listing),
                   checked: ["第一季/时轨之门 S01E01.mkv", "第一季/时轨之门 S01E02.mkv", "星环战记 1.mp4"], // l10n-ignore
                   stems: ["第一季/时轨之门 S01E01.mkv": "时轨之门 第1集", "第一季/时轨之门 S01E02.mkv": "时轨之门 第1集", "星环战记 1.mp4": ""]) // l10n-ignore
        return model
    }

    static func planEmpty() -> FileOrganizerModel {
        let model = fresh()
        model.seed(page: .files, listing: .loaded(FileOrganizerRules.Listing()))
        return model
    }

    private static func previewState(of model: FileOrganizerModel, newFolders: [String] = [], expired: Bool = false) -> FileOrganizerModel.PreviewState {
        let rows = model.plan.map { item in
            FileOrganizerModel.PreviewRow(from: item.from, to: item.to, isInNewFolder: item.to.map { path in newFolders.contains { path.hasPrefix($0 + "/") } } ?? false)
        }
        return FileOrganizerModel.PreviewState(id: UUID(uuidString: "00000000-0000-0000-0000-0000000000B1")!, action: model.mode == .quarantine ? .trash : .move,
                                               rows: rows, missingParents: newFolders, deadline: Date().addingTimeInterval(240), isExpired: expired)
    }

    static func preview(newFolders: [String] = [], expired: Bool = false) -> FileOrganizerModel {
        let model = fresh()
        let destination: FileOrganizerModel.DestinationChoice = newFolders.isEmpty ? .original : .newFolder
        model.seed(page: .files, listing: .loaded(listing), checked: renamedChecked, stems: renamedStems, destination: destination,
                   newFolderName: newFolders.first ?? "")
        model.seed(page: .preview, listing: nil, checked: renamedChecked, stems: renamedStems, destination: destination,
                   newFolderName: newFolders.first ?? "", preview: previewState(of: model, newFolders: newFolders, expired: expired))
        return model
    }

    static func quarantinePreview() -> FileOrganizerModel {
        let model = fresh()
        model.seed(page: .files, mode: .quarantine, listing: .loaded(listing), checked: ["星环战记 预告.mp4"]) // l10n-ignore
        model.seed(page: .preview, mode: .quarantine, listing: nil, checked: ["星环战记 预告.mp4"], preview: previewState(of: model)) // l10n-ignore
        return model
    }

    static func executing() -> FileOrganizerModel {
        let model = fresh()
        model.seed(page: .working(.executing(3)), listing: .loaded(listing))
        return model
    }

    static func result(undone: Bool = false) -> FileOrganizerModel {
        let model = fresh()
        let outcome = undone
            ? FileOrganizerModel.Outcome(kind: .success, title: FL("已撤回"), message: FL("\(3) 个文件已回到整理前的位置。"))
            : FileOrganizerModel.Outcome(kind: .success, title: FL("已整理 \(3) 个文件"), message: FL("影院会重新扫描这个来源。"),
                                         undoable: firstReceipt, canQuarantine: true)
        model.seed(page: .result, listing: .loaded(listing), outcome: outcome)
        return model
    }

    static func failedUnchanged() -> FileOrganizerModel {
        let model = fresh()
        model.seed(page: .result, listing: .loaded(listing),
                   outcome: .init(kind: .failure, title: FL("没有整理任何文件"), message: FileOrganizerRules.message(for: .changed, context: .execute), canEdit: true))
        return model
    }

    static func recoveryNeeded() -> FileOrganizerModel {
        let model = fresh()
        model.seed(page: .result, listing: .loaded(listing),
                   outcome: .init(kind: .failure, title: FL("整理在中途停止了"),
                                  message: FL("有些文件已经移动，有些还没有。点“继续处理”，Flayer 会把能安全退回的文件退回原处。"), recover: fourthReceipt))
        return model
    }

    /// `focusUnfinished` opens the list scrolled to the unfinished record, as the recovery notice does; without it the list stands at its top.
    static func history(focusUnfinished: Bool = false) -> FileOrganizerModel {
        let model = fresh(startOn: .history)
        let now = Date(timeIntervalSinceReferenceDate: 787_000_000)
        func entries(_ pairs: [(String, String?)]) -> [FileOrganizerModel.PreviewRow] {
            pairs.map { FileOrganizerModel.PreviewRow(from: $0.0, to: $0.1, isInNewFolder: false) }
        }
        let rows: [FileOrganizerModel.HistoryRow] = [
            .init(id: firstReceipt, date: now, action: .move, phase: .applied,
                  entries: entries([("时轨之门 S01E02.mkv", "第一季/时轨之门 第2集.mkv"), ("时轨之门 S01E02.zh.srt", "第一季/时轨之门 第2集.zh.srt"), // l10n-ignore
                                    ("星环战记 1.mp4", "星环战记 第1集.mp4")]), inQuarantine: false), // l10n-ignore
            .init(id: secondReceipt, date: now.addingTimeInterval(-86_400), action: .trash, phase: .applied,
                  entries: entries([("星环战记 预告.mp4", nil), ("星环战记 预告.zh.srt", nil)]), inQuarantine: true), // l10n-ignore
            .init(id: thirdReceipt, date: now.addingTimeInterval(-172_800), action: .move, phase: .undone,
                  entries: entries([("晴空物语 第3集.mkv", "晴空物语 03.mkv")]), inQuarantine: false), // l10n-ignore
            .init(id: fourthReceipt, date: now.addingTimeInterval(-345_600), action: .move, phase: .applying,
                  entries: entries([("时轨之门 S01E01.mkv", "第一季/时轨之门 第1集.mkv"), ("时轨之门 S01E01.zh.srt", "第一季/时轨之门 第1集.zh.srt")]), inQuarantine: false), // l10n-ignore
        ]
        model.seed(page: .files, tab: .history, listing: .loaded(listing),
                   history: .loaded(focusUnfinished ? rows : Array(rows.prefix(3))),
                   expanded: focusUnfinished ? [fourthReceipt] : [], focus: focusUnfinished ? fourthReceipt : nil)
        return model
    }

    static func historyEmpty() -> FileOrganizerModel {
        let model = fresh(startOn: .history)
        model.seed(page: .files, tab: .history, listing: .loaded(listing), history: .loaded([]))
        return model
    }
}
