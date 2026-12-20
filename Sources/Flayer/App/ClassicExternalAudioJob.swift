import AVFoundation
import Foundation

/// Replacing an AVPlayerItem is a commit, not part of asynchronous track discovery.
/// Only the newest request for the same engine generation *and* item may commit.
@MainActor
final class ClassicExternalAudioJob {
    private var sequence: UInt64 = 0
    private var task: Task<Void, Never>?

    func cancel() {
        sequence &+= 1
        task?.cancel()
        task = nil
    }

    @discardableResult
    func load<Item: AnyObject, Value>(
        generation: @escaping @MainActor () -> Int,
        item: @escaping @MainActor () -> Item?,
        prepare: @escaping @MainActor () async throws -> Value,
        install: @escaping @MainActor (Value) -> Void,
        failed: @escaping @MainActor (Error) -> Void
    ) -> Task<Void, Never>? {
        cancel()
        guard let originalItem = item() else { return nil }
        let originalGeneration = generation(), request = sequence
        let job = Task { @MainActor [weak self, weak originalItem] in
            guard let self else { return }
            defer { if self.sequence == request { self.task = nil } }
            let current = { @MainActor in
                !Task.isCancelled && self.sequence == request && originalItem != nil &&
                    generation() == originalGeneration && item() === originalItem
            }
            guard current() else { return }
            do {
                let value = try await prepare()
                guard current() else { return }
                install(value)
            } catch {
                if current(), !(error is CancellationError) { failed(error) }
            }
        }
        task = job
        return job
    }

    static func composition(video: AVAsset, audioURL: URL) async throws -> AVMutableComposition? {
        let audio = AVURLAsset(url: audioURL)
        let videoTracks = try await video.loadTracks(withMediaType: .video)
        try Task.checkCancellation()
        guard let audioTrack = try await audio.loadTracks(withMediaType: .audio).first else { return nil }
        try Task.checkCancellation()
        let output = AVMutableComposition()
        if !videoTracks.isEmpty {
            let duration = try await video.load(.duration)
            for track in videoTracks {
                try Task.checkCancellation()
                if let target = output.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) {
                    try target.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: track, at: .zero)
                }
            }
        }
        let duration = try await audio.load(.duration)
        try Task.checkCancellation()
        guard let target = output.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            return nil
        }
        try target.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: audioTrack, at: .zero)
        return output
    }
}
