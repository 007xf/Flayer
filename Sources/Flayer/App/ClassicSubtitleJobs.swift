import Foundation

/// Work for one intent in the classic subtitle interface. A URL (or a track
/// index) is not a generation: A -> B -> A and a reload must invalidate old work.
@MainActor
final class ClassicSubtitleJobs {
    private struct Ticket: Equatable {
        let request: UInt64
        let media: Int
        let document: UInt64
        let cache: UUID?
    }

    private let subtitles: SubtitleController
    private let mediaGeneration: () -> Int
    private let cacheGeneration: () -> UUID?
    private var applying = false
    private var sequence: UInt64 = 0
    private var active: Ticket?
    private var task: Task<Void, Never>?

    init(subtitles: SubtitleController, mediaGeneration: @escaping () -> Int,
         cacheGeneration: @escaping () -> UUID?) {
        self.subtitles = subtitles
        self.mediaGeneration = mediaGeneration
        self.cacheGeneration = cacheGeneration
        subtitles.onDocumentRevisionChanged = { [weak self] in self?.cancelIfStale() }
    }

    private func currentTicket() -> Ticket {
        Ticket(request: sequence, media: mediaGeneration(), document: subtitles.documentRevision, cache: cacheGeneration())
    }

    func cancel() {
        active = nil
        task?.cancel()
        task = nil
    }

    func cancelIfStale() {
        if !applying, let active, active != currentTicket() { cancel() }
    }

    private func apply<T>(_ work: () throws -> T) rethrows -> T {
        applying = true
        defer { applying = false }
        return try work()
    }

    private typealias Check = @MainActor () throws -> Void

    /// Tests freshness at every suspension boundary, including callbacks that can
    /// enter AppKit's nested modal loop. Suppress both stale success and stale errors.
    @discardableResult
    private func begin(while allowed: @escaping @MainActor () -> Bool,
                       failed: @escaping @MainActor (Error) -> Void,
                       work: @escaping @MainActor (@escaping Check) async throws -> Void) -> Task<Void, Never> {
        cancel()
        sequence &+= 1
        let ticket = currentTicket()
        active = ticket
        let current: Check = { [weak self] in
            guard let self, !Task.isCancelled, self.active == ticket,
                  self.currentTicket() == ticket, allowed() else { throw CancellationError() }
        }
        let job = Task { @MainActor [weak self] in
            defer {
                if let self, self.active == ticket { self.active = nil; self.task = nil }
            }
            do {
                try current()
                try await work(current)
            } catch is CancellationError {
                // A superseded request has no result or status to publish.
            } catch {
                if (try? current()) != nil { failed(error) }
            }
        }
        task = job
        return job
    }

    /// Capture the input at the time of the action, not when its task is first scheduled.
    @discardableResult
    func translate(after delay: @escaping @MainActor () async throws -> Void = {},
                   while allowed: @escaping @MainActor () -> Bool = { true },
                   using translate: @escaping @MainActor ([String]) async throws -> [String],
                   started: @escaping @MainActor () -> Void = {},
                   applied: @escaping @MainActor () -> Void,
                   failed: @escaping @MainActor (Error) -> Void) -> Task<Void, Never> {
        let input = subtitles.cues.map(\.text)
        return begin(while: allowed, failed: failed) { [subtitles] check in
            try await delay()
            try check()
            started()
            try check()
            let lines = try await translate(input)
            try check()
            guard self.apply({ subtitles.applyTranslatedLines(lines) }) else {
                throw SubtitleOnlineError.invalidResponse("subtitle cue count")
            }
            applied()
        }
    }

    @discardableResult
    func selectAndDownload<Choice>(
        while allowed: @escaping @MainActor () -> Bool = { true },
        search: @escaping @MainActor () async throws -> [Choice],
        choose: @escaping @MainActor ([Choice]) -> Choice?,
        noResults: @escaping @MainActor () -> Void,
        downloading: @escaping @MainActor (Choice) -> Void,
        fetch: @escaping @MainActor (Choice) async throws -> Data,
        install: @escaping @MainActor (Choice, Data) throws -> Void,
        failed: @escaping @MainActor (Error) -> Void
    ) -> Task<Void, Never> {
        begin(while: allowed, failed: failed) { check in
            let hits = try await search()
            try check()
            guard !hits.isEmpty else { noResults(); return }
            guard let selected = choose(hits) else { return }
            try check()
            downloading(selected)
            try check()
            let bytes = try await fetch(selected)
            try check()
            // Synchronous on MainActor: no gap between the last check and disk or UI effects.
            try self.apply { try install(selected, bytes) }
        }
    }

    @discardableResult
    func download(fetch: @escaping @MainActor () async throws -> Data,
                  install: @escaping @MainActor (Data) throws -> Void,
                  failed: @escaping @MainActor (Error) -> Void) -> Task<Void, Never> {
        begin(while: { true }, failed: failed) { check in
            let bytes = try await fetch()
            try check()
            try self.apply { try install(bytes) }
        }
    }
}
