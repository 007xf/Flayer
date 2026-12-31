import Foundation

// What the views of a save draw. Values only: every text is final, already cleared of links and passcodes, and shown as it is.

/// The state of a save in its result row; the row has none while nothing was started.
enum VodPanSouSaveStage: Equatable {
    /// QuarkFS is being asked. The user can cancel.
    case checking
    /// One of the windows of this save is open.
    case asking
    /// Sent. There is no way to cancel.
    case saving
    case stopped(VodPanSouSaveNotice)
    case saved(VodPanSouSavedCard)
}

struct VodPanSouSavedCard: Equatable {
    /// The state of the save, or why a video could not be opened.
    var message: String
    struct SavedVideoRow: Equatable, Identifiable {
        /// Its place in the playing order.
        let id: Int
        var name: String
        var detail: String
    }
    /// What else to say, for example how many files are not listed.
    var notes: [String] = []
    var videos: [SavedVideoRow] = []
    /// A video is being looked for or opened.
    var isOpening = false
}

/// Everything the confirmation window shows.
struct VodPanSouSaveReview: Equatable {
    var title: String
    /// The name of the share when it says more than the title.
    var subtitle: String
    var fileCount: String
    var totalSize: String
    var location: String
    var freeSpace: String
    var warnings: [String] = []
    var notes: [String] = []
}
enum VodPanSouSaveDecision: Equatable, Sendable { case save, changeFolder }

/// Everything the folder window shows.
struct VodPanSouFolderListing: Equatable {
    struct Folder: Equatable, Identifiable { let id: String; var name: String }
    enum Reading: Equatable { case busy, done, failed(String) }
    struct FolderMessage: Equatable { var text: String; var isWarning = true; var offersReload = false }

    /// Where the user is, for example 夸克网盘/剧集.
    var location: String
    var isRoot = true
    /// The folder saves go to now, when there is one.
    var remembered: String?
    var folders: [Folder] = []
    var reading = Reading.busy
    /// 载入更多 is offered; `isReadingMore` while it runs.
    var hasMore = false
    var isReadingMore = false
    var skippedNote: String?
    var newName = ""
    var isCreating = false
    /// About the typed name, or what became of a new folder.
    var message: FolderMessage?
    /// Why the last 载入更多 brought nothing.
    var nextPageProblem: String?
    /// A second failure in a row has the same sentence, and may come before the view saw that the first one was gone.
    var nextPageFailures = 0
    /// The window has room for one sentence. `message` is back as soon as the page is read again, and its button never goes.
    var shown: FolderMessage? { nextPageProblem.map { .init(text: $0, offersReload: message?.offersReload == true) } ?? message }

    /// 存到这里 waits while a name is typed, so that Return does one thing.
    var canChoose: Bool { reading == .done && !isCreating && name.isEmpty }
    var canCreate: Bool { reading == .done && !isCreating && !name.isEmpty && !isNameInvalid }
    /// The typed name cannot be the name of a folder.
    var isNameInvalid: Bool { !name.isEmpty && VodPanSouDestination.nameProblem(name) != nil }
    private var name: String { newName.trimmingCharacters(in: .whitespacesAndNewlines) }
}
/// What the folder window asks for. `open` takes the id of a listed folder.
struct VodPanSouFolderActions {
    var goUp: () -> Void = {}
    var open: (String) -> Void = { _ in }
    var readMore: () -> Void = {}
    /// Reads the folder again: 重试 and 重新载入.
    var reload: () -> Void = {}
    var setName: (String) -> Void = { _ in }
    var create: () -> Void = {}
    var choose: () -> Void = {}
    var cancel: () -> Void = {}
}
