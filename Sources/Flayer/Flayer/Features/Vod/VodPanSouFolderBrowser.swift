import Foundation

/// How the folder window ended. Closing it is `cancelled`.
enum VodPanSouFolderChoice: Equatable {
    case chosen(VodPanSouDestination)
    case cancelled
    /// No folder can be chosen now, for the reason the row shows.
    case stopped(VodPanSouSaveNotice)
}

/// The folder window: walks through the folders of the drive and makes new ones. It saves nothing.
@MainActor @Observable final class VodPanSouFolderBrowser {
    private(set) var listing: VodPanSouFolderListing
    @ObservationIgnored private let service: any QuarkFSSaveServing
    @ObservationIgnored private let size: (Int64) -> String
    @ObservationIgnored private let finish: (VodPanSouFolderChoice) -> Void
    /// From the root down to where the user is.
    @ObservationIgnored private var places: [VodPanSouDestination]
    @ObservationIgnored private var nextPage = 1
    @ObservationIgnored private var skipped = 0
    /// An answer counts only while its number is this one.
    @ObservationIgnored private var question = 0
    @ObservationIgnored private var reading: Task<Void, Never>?
    static let emptyPagesInARow = 5
    static let lastPage = 100

    init(root: VodPanSouDestination, remembered: VodPanSouDestination?, service: any QuarkFSSaveServing, size: @escaping (Int64) -> String,
         finish: @escaping (VodPanSouFolderChoice) -> Void) {
        places = [root]
        self.service = service; self.size = size; self.finish = finish
        listing = .init(location: root.spoken, remembered: remembered?.spoken)
    }

    var actions: VodPanSouFolderActions {
        .init(goUp: { [weak self] in self?.goUp() }, open: { [weak self] in self?.open($0) }, readMore: { [weak self] in self?.readMore() },
              reload: { [weak self] in self?.reload() }, setName: { [weak self] in self?.setName($0) }, create: { [weak self] in self?.create() },
              choose: { [weak self] in self?.choose() }, cancel: { [weak self] in self?.end(.cancelled) })
    }

    private var place: VodPanSouDestination { places[places.count - 1] }

    /// Reads the folder where the user is from its first page.
    func reload(saying message: VodPanSouFolderListing.FolderMessage? = nil) {
        guard !listing.isCreating else { return }
        listing = .init(location: place.spoken, isRoot: places.count == 1, remembered: listing.remembered, newName: listing.newName,
                        message: message ?? Self.message(about: listing.newName))
        nextPage = 1; skipped = 0
        read()
    }

    private func goUp() {
        guard places.count > 1, !listing.isCreating else { return }
        places.removeLast()
        enter()
    }
    private func open(_ id: String) {
        guard !listing.isCreating, let folder = listing.folders.first(where: { $0.id == id }), let next = place.subfolder(id: id, name: folder.name)
        else { return }
        places.append(next)
        enter()
    }
    private func enter() {
        listing.newName = ""
        reload()
    }
    private func readMore() {
        guard listing.hasMore, !listing.isReadingMore, listing.reading == .done, !listing.isCreating else { return }
        listing.isReadingMore = true
        listing.nextPageProblem = nil
        read()
    }

    private func read() {
        question += 1
        let mine = question, folder = place
        reading?.cancel()
        reading = Task {
            var emptyPages = 0
            while true {
                do {
                    let page = try await service.folders(in: folder.folderID, accountID: folder.accountID, page: nextPage)
                    guard question == mine else { return }
                    guard page.accountId == folder.accountID, page.parentFolderId == folder.folderID else { throw QuarkFSSaveError.noAnswer }
                    let known = Set(listing.folders.map(\.id))
                    let fresh = page.folders.filter { !known.contains($0.folderId) }
                    let usable = fresh.filter { folder.subfolder(id: $0.folderId, name: $0.name) != nil }
                    skipped += page.skippedFolderCount + fresh.count - usable.count
                    listing.folders += usable.map { .init(id: $0.folderId, name: $0.name) }
                    listing.skippedNote = skipped == 0 ? nil : FL("有 \(skipped) 个文件夹的名字无法识别，没有列出来。")
                    nextPage += 1
                    listing.hasMore = page.hasMore && nextPage <= Self.lastPage
                    emptyPages = usable.isEmpty ? emptyPages + 1 : 0
                    if listing.hasMore, usable.isEmpty, emptyPages < Self.emptyPagesInARow { continue }
                    listing.reading = .done
                    listing.isReadingMore = false
                } catch {
                    guard question == mine else { return }
                    failed(error)
                }
                return
            }
        }
    }

    private func failed(_ error: any Error) {
        let more = listing.isReadingMore
        listing.isReadingMore = false
        switch VodPanSouSaveText.folderVerdict(error, creating: false, size: size) {
        case .close(let notice): end(.stopped(notice))
        case .backToTop(let text) where places.count > 1: goToTop(saying: text)
        case .backToTop(let text), .stay(let text, _):
            // What is listed already stays usable when only the next page is missing.
            if more {
                listing.nextPageProblem = text
                listing.nextPageFailures += 1
            } else { listing.reading = .failed(text) }
        }
    }
    private func goToTop(saying text: String) {
        places.removeSubrange(1...)
        listing.newName = ""
        reload(saying: .init(text: text))
    }

    private func setName(_ name: String) {
        guard !listing.isCreating else { return }
        listing.newName = name
        listing.message = Self.message(about: name)
        listing.nextPageProblem = nil
    }
    /// What is wrong with a typed name, or why 存到这里 waits.
    private static func message(about name: String) -> VodPanSouFolderListing.FolderMessage? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let problem = VodPanSouDestination.nameProblem(trimmed) { return .init(text: problem) }
        return .init(text: FL("先点“新建”，或清空名字。"), isWarning: false)
    }

    /// One click sends one request, whatever becomes of it.
    private func create() {
        let name = listing.newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard listing.canCreate else { return }
        reading?.cancel()
        listing.isReadingMore = false
        listing.isCreating = true
        listing.message = nil
        listing.nextPageProblem = nil
        question += 1
        let mine = question, parent = place, id = UUID()
        Task {
            let result: Result<VodPanSouDestination, any Error>
            do { result = .success(try await service.createFolder(name, in: parent, id: id)) } catch { result = .failure(error) }
            guard question == mine else { return }
            listing.isCreating = false
            switch result {
            case .success(let folder):
                places.append(folder)
                enter()
            case .failure(let error):
                switch VodPanSouSaveText.folderVerdict(error, creating: true, size: size) {
                case .close(let notice): end(.stopped(notice))
                case .backToTop(let text): goToTop(saying: text)
                case .stay(let text, let unsure): listing.message = .init(text: text, offersReload: unsure)
                }
            }
        }
    }

    private func choose() {
        guard listing.canChoose else { return }
        end(.chosen(place))
    }
    /// Stops any in-flight folder read and invalidates pending replies (e.g. when the sheet closes without pressing 取消).
    func stop() {
        question += 1
        reading?.cancel()
        reading = nil
    }

    /// A request for a new folder that is under way is not taken back; its answer finds nobody.
    private func end(_ choice: VodPanSouFolderChoice) {
        stop()
        finish(choice)
    }
}
