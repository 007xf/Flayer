import Foundation

/// What the transcription panel needs from the player session: the item that would be recognised, the stored result of this
/// video and the two actions on it. `FlayerSession` is the real one; tests hand in a double.
@MainActor
protocol TranscriptionBackend: AnyObject {
    func transcriptionInput() throws -> TranscriptionInput
    func cachedTranscript(for input: TranscriptionInput, variant: TranscriptVariant) async -> CachedTranscript?
    func useCachedTranscript(_ entry: CachedTranscript, for input: TranscriptionInput) async throws -> Bool
    /// The readable name of a stored result and whether it is loaded into the player as a subtitle track right now.
    func storedTranscriptFacts(_ entry: CachedTranscript) -> (name: String, inUse: Bool)
    /// Where the current item stands (`PlaybackItemState`): the panel says when it is still loading or failed to load.
    var transcriptionItemStage: PlaybackItemState.Stage { get }
}

extension TranscriptionBackend {
    /// A backend that knows nothing of an item's stage reports a loaded one.
    var transcriptionItemStage: PlaybackItemState.Stage { .ready }
}

extension FlayerSession: TranscriptionBackend {
    func storedTranscriptFacts(_ entry: CachedTranscript) -> (name: String, inUse: Bool) {
        controller.storedTranscriptFacts(entry)
    }

    var transcriptionItemStage: PlaybackItemState.Stage { controller.item.stage }
}

extension PlaybackCoordinator {
    /// The name the stored result goes by in the subtitle list (the sidecar's record), and whether one of the loaded tracks is this file.
    func storedTranscriptFacts(_ entry: CachedTranscript) -> (name: String, inUse: Bool) {
        let target = entry.subtitle.resolvingSymlinksInPath()
        let name = transcriptCache.result(at: entry.subtitle)?.displayName ?? entry.subtitle.lastPathComponent
        let loaded = model.tracks.contains { track in
            guard track.id.kind == .subtitle, track.isExternal, let url = aiSubtitleFile(for: track.id) else { return false }
            return url.resolvingSymlinksInPath() == target
        }
        return (name, loaded)
    }
}

/// What the panel will recognise, in the back end's own words when it refuses.
enum TranscriptionSourceStatus: Equatable {
    /// An item that can be recognised: its name and where it comes from.
    case ready(name: String, kind: TranscriptionInput.Kind)
    /// Nothing is playing yet.
    case none(String)
    /// The source cannot be recognised (a live stream, an unsupported address); the reason as the back end words it.
    case refused(String)
    /// The item is still being opened: its name and kind once they are known (a run can start then), nil while it is resolved.
    case loading(name: String?, kind: TranscriptionInput.Kind?)
    /// The item failed to open; the back end's sentence.
    case failed(String)

    var isReady: Bool { if case .ready = self { return true } else { return false } }
    var isLoading: Bool { if case .loading = self { return true } else { return false } }
    var refusal: String? { if case .refused(let reason) = self { return reason } else { return nil } }

    /// The kind of a source that is known (ready, or loading with its kind known).
    var kind: TranscriptionInput.Kind? {
        switch self {
        case .ready(_, let kind): return kind
        case .loading(_, let kind): return kind
        default: return nil
        }
    }

    @MainActor
    static func resolve(_ backend: any TranscriptionBackend) -> Self {
        let stage = backend.transcriptionItemStage
        do {
            let input = try backend.transcriptionInput()
            if stage == .resolving || stage == .loading { return .loading(name: input.displayName, kind: input.kind) }
            return .ready(name: input.displayName, kind: input.kind)
        } catch TranscriptionInputError.noMedia {
            return .none(TranscriptionInputError.noMedia.errorDescription ?? "")
        } catch TranscriptionInputError.loading {
            return .loading(name: nil, kind: nil)
        } catch TranscriptionInputError.failed {
            return .failed(TranscriptionInputError.failed.errorDescription ?? "")
        } catch {
            return .refused(TranscriptionPipelineMessages.reason(error))
        }
    }

    /// The word for where the item comes from.
    static func kindText(_ kind: TranscriptionInput.Kind) -> String {
        switch kind {
        case .localFile: return FL("本地文件")
        case .driveFile: return FL("网络硬盘")
        case .directURL: return FL("网络地址")
        case .webVideo: return FL("网页视频")
        case .mediaServer: return FL("媒体服务器")
        }
    }

    /// A source that is fetched over the network: its first step reads the audio from there rather than from a file.
    static func isRemote(_ kind: TranscriptionInput.Kind) -> Bool { kind != .localFile }
}

/// The stored result of the video that is playing, as the panel offers it.
struct StoredTranscriptInfo: Equatable {
    let name: String
    let date: Date?
    let lineCount: Int?
    /// The file is one of the loaded subtitle tracks already (automatic reuse attached it, or an earlier "use").
    var inUse: Bool
    /// The cache entry the actions use; nil for a snapshot.
    var entry: CachedTranscript?
}
