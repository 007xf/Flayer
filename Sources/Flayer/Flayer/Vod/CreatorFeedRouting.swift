import Foundation

enum CreatorActivation: Equatable, Sendable { case playing, openedOriginal, openedHomepage }
/// Only a human-initiated call can enter this router. Parsing/refreshing never calls either callback.
@MainActor enum CreatorFeedRouting {
    typealias Player = @MainActor (URL, String) async throws -> Bool
    typealias Browser = @MainActor (URL) -> Bool
    static func activate(_ action: CreatorAction, homepage: Bool = false, stillCurrent: @escaping @MainActor () async -> Bool,
                         play: Player, browse: Browser) async throws -> CreatorActivation {
        try Task.checkCancellation()
        guard await stillCurrent() else { throw CreatorFeedError.stale }; try Task.checkCancellation()
        switch action {
        case .website(let url):
            guard CreatorFeedInput.url(url.absoluteString) != nil, browse(url) else { throw CreatorFeedError.cannotOpen }
            return homepage ? .openedHomepage : .openedOriginal
        case .media(let url, let title, let original):
            guard CreatorFeedInput.url(url.absoluteString) != nil else { throw CreatorFeedError.invalidURL }
            if try await play(url,title) { return .playing }
            // A decoder failure can open the original article after this click. Cancellation, replacement,
            // opt-out, deleted entries or a newer media selection must NOT pop open a stale webpage.
            try Task.checkCancellation()
            guard await stillCurrent() else { throw CreatorFeedError.stale }; try Task.checkCancellation()
            guard let original else { throw CreatorFeedError.notPlayable }
            guard CreatorFeedInput.url(original.absoluteString) != nil, browse(original) else { throw CreatorFeedError.cannotOpen }
            return .openedOriginal
        }
    }
}
