import Foundation

/// A visit owns one initial picture attempt (frame or cover) and at most one leaving replacement.
@MainActor
final class LiveHistoryPicture {
    let visit: LiveHistoryVisit
    let cover: URL?
    let generation: UInt64
    let privacyEpoch: UInt64
    let capture = PlaybackArtworkCapture()
    var initialTask: Task<Void, Never>?
    var wrotePicture = false
    var wroteLeavingPicture = false
    init(_ visit: LiveHistoryVisit, cover: URL?, generation: UInt64, privacyEpoch: UInt64) {
        self.visit = visit; self.cover = cover; self.generation = generation; self.privacyEpoch = privacyEpoch
    }
}

enum LiveRoomPicture {
    static let maximumEdge = 640
    static let maximumDownload = 2 * 1024 * 1024
    typealias Fetch = @Sendable (URL) async throws -> Data
    typealias Encode = @Sendable (RGBFrame) async -> Data?
    static let fetch: Fetch = { url in
        try await VodPublicMetadataTransport().get(url, timeout: 2, cap: maximumDownload, userAgent: "Flayer")
    }

    /// No login cookies/headers, redirects or local destinations. The pinned public transport
    /// also rejects DNS answers for private addresses and bounds the transfer before buffering.
    static func coverJPEG(_ address: URL?, fetch: Fetch) async -> Data? {
        guard let url = address, url.scheme?.lowercased() == "https", url.port == nil || url.port == 443,
              VodPublicMetadataTransport().permitted(url), !Task.isCancelled,
              let bytes = try? await fetch(url), !Task.isCancelled, bytes.count <= maximumDownload else { return nil }
        return LiveHistoryJPEG.normalizeCover(bytes, maximumEdge: maximumEdge)
    }

    static func encodeFrame(_ frame: RGBFrame) async -> Data? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: frameJPEG(frame))
            }
        }
    }

    static func frameJPEG(_ frame: RGBFrame?) -> Data? {
        guard let frame, frame.width > 0, frame.height > 0,
              PosterFrameScorer.score(frame.croppingBlackBars()).isAcceptable else { return nil }
        // Score the visible content, but keep its original aspect and framing.
        return LiveHistoryJPEG.encodeFrame(frame, maximumEdge: maximumEdge)
    }
}

/// Canceling a slow decoder must not hold up the fallback. A task group would wait for a losing child.
@MainActor
final class LiveLeavingFrame {
    typealias Deadline = @Sendable () async throws -> Void
    private var continuation: CheckedContinuation<RGBFrame?, Never>?
    private var sampleTask: Task<Void, Never>?
    private var timer: Task<Void, Never>?

    func read(deadline: @escaping Deadline, sample: @escaping @MainActor () async -> RGBFrame?) async -> RGBFrame? {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            self.sampleTask = Task { [weak self] in
                let frame = await sample()
                self?.finish(frame)
            }
            self.timer = Task {
                do { try await deadline() } catch { return }
                self.finish(nil)
            }
        }
    }

    private func finish(_ frame: RGBFrame?) {
        guard let continuation else { return }
        self.continuation = nil
        sampleTask?.cancel(); sampleTask = nil
        timer?.cancel(); timer = nil
        continuation.resume(returning: frame)
    }
}
