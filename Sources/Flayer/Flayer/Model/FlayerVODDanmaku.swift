import Foundation

/// Time-coded danmaku for on-demand media (弹弹play). Emits each comment when playback
/// passes its timestamp; seeking re-positions the cursor instead of replaying a burst.
@MainActor
final class FlayerVODDanmaku {
    let id = UUID()
    let title: String
    let items: [FlayerDanmakuItem]
    /// The media these comments were loaded for; nil when unknown.
    let mediaURL: URL?
    private var cursor = 0
    private var lastPosition = -1.0

    init(title: String, items: [FlayerDanmakuItem], mediaURL: URL?) {
        self.title = title
        self.items = items.sorted { $0.time < $1.time }
        self.mediaURL = mediaURL
    }

    /// Episode 1's comments must not play over episode 2 when the queue moves on.
    func belongs(to media: URL?) -> Bool { mediaURL == nil || mediaURL == media }

    func stream(model: FlayerPlayerModel) -> AsyncStream<FlayerDanmakuItem> {
        AsyncStream { continuation in
            let task = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(100))
                    guard let self else { break }
                    let playing: Bool
                    if case .playing = model.phase { playing = true } else { playing = false }
                    for item in self.advance(to: model.position, rate: model.rate, playing: playing) { continuation.yield(item) }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Items whose time was crossed since the previous call. A backwards move or a jump larger
    /// than normal playback progress counts as a seek and only re-positions the cursor.
    func advance(to position: Double, rate: Double, playing: Bool) -> [FlayerDanmakuItem] {
        let tolerance = max(1.5, rate * 0.6)
        defer { lastPosition = position }
        guard playing else { return [] }
        if lastPosition < 0 || position < lastPosition - 0.05 || position - lastPosition > tolerance {
            cursor = items.firstIndex { $0.time >= position } ?? items.count
            return []
        }
        var crossed: [FlayerDanmakuItem] = []
        while cursor < items.count, items[cursor].time <= position {
            if crossed.count < 40 { crossed.append(items[cursor]) }
            cursor += 1
        }
        return crossed
    }
}
