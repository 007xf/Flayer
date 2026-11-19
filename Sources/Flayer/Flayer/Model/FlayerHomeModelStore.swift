import Combine
import Foundation

/// Keeps the prepared home model: one read of the library on a background thread (`HomeLibraryReader`, one statement), the titles
/// built from it off the main actor, published when the result differs from what is shown. It refreshes when the library's recent
/// list changes and when asked (the home screen asks when it appears, because a resume position is written during playback
/// without a change notification). Requests that arrive while a build is running are folded into one more build.
@MainActor
final class FlayerHomeModelStore: ObservableObject {
    @Published private(set) var model = HomeModel.empty
    /// The first build has finished (before that, `model` is empty because nothing was read yet, not because there is no history).
    @Published private(set) var hasLoaded = false

    let reader: HomeLibraryReader
    private let builder: HomeModelBuilder
    private let rowLimit: Int
    private weak var library: MediaLibrary?
    private var subscription: AnyCancellable?
    private var current: Task<Void, Never>?
    private var dirty = false
    /// Builds finished (for tests).
    private(set) var builds = 0

    init(library: MediaLibrary, builder: HomeModelBuilder = HomeModelBuilder(), rowLimit: Int = HomeLibraryReader.defaultRowLimit) {
        self.library = library
        self.reader = HomeLibraryReader(databaseURL: library.databaseURL)
        self.builder = builder
        self.rowLimit = rowLimit
    }

    deinit {
        subscription?.cancel()
        current?.cancel()
        reader.close()
    }

    /// Follows the library: the model is rebuilt after its recent list changes (changes that come in a burst give one build).
    func start() {
        guard subscription == nil, let library else { return }
        subscription = library.$recentItems.dropFirst().debounce(for: .milliseconds(120), scheduler: RunLoop.main).sink { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func refresh() {
        if current != nil { dirty = true; return }
        current = Task { [weak self] in await self?.loop() }
    }

    /// Refreshes and returns when the model reflects the library at the time of the call (for tests and for code that needs the result).
    func refreshAndWait() async {
        refresh()
        while let running = current { await running.value }
    }

    private func loop() async {
        repeat {
            dirty = false
            let reader = self.reader, builder = self.builder, limit = rowLimit
            let built = await Task.detached(priority: .userInitiated) { builder.build(rows: reader.rows(limit: limit)) }.value
            builds += 1
            if built != model { model = built }
            hasLoaded = true
        } while dirty && !Task.isCancelled
        current = nil
    }
}
