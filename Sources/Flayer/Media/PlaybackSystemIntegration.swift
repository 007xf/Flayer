import AppKit
import AVKit
import AVFoundation
import CoreMedia
import CoreVideo
import MediaPlayer
import Observation
import Combine
import Accelerate

@MainActor protocol PlaybackNowPlayingRegistration: AnyObject { func stop() }

@MainActor
public final class PlaybackNowPlayingController: PlaybackNowPlayingRegistration {
    private weak var controller: (any FlayerPlayerControlling)?
    private let allowsCommand: @MainActor (any FlayerPlayerControlling) -> Bool
    private var registrations: [(MPRemoteCommand, Any)] = []
    private var active = true
    private var queueObservation: AnyCancellable?
    private var lastNavigation: NavigationAvailability?

    struct NavigationAvailability: Equatable {
        let canSeek: Bool
        let canChangeRate: Bool
        let canNext: Bool
        let canPrevious: Bool
    }

    /// System media controls must advertise only operations the current item and queue will accept.
    static func navigationAvailability(model: FlayerPlayerModel, queue: PlaylistStore?) -> NavigationAvailability {
        let loaded = model.media != nil
        return .init(canSeek: loaded && model.capabilities.canSeek,
                     canChangeRate: loaded && model.capabilities.canChangeRate,
                     canNext: queue?.canGoNext == true, canPrevious: queue?.canGoPrevious == true)
    }
    private func updateNavigation(model: FlayerPlayerModel) {
        let queue = (controller as? PlaybackCoordinator)?.playlist
        let state = Self.navigationAvailability(model: model, queue: queue)
        guard state != lastNavigation else { return }
        lastNavigation = state
        let remote = MPRemoteCommandCenter.shared()
        remote.nextTrackCommand.isEnabled = state.canNext
        remote.previousTrackCommand.isEnabled = state.canPrevious
        remote.skipForwardCommand.isEnabled = state.canSeek
        remote.skipBackwardCommand.isEnabled = state.canSeek
        remote.changePlaybackPositionCommand.isEnabled = state.canSeek
        remote.changePlaybackRateCommand.isEnabled = state.canChangeRate
    }
    /// Control Center artwork: one poster frame per media, fetched once off the main path.
    private struct ArtworkItem: Equatable {
        let source: URL
        let generation: UInt64?
    }
    private var artworkItem: ArtworkItem?
    private var artwork: MPMediaItemArtwork?
    private var artworkTask: Task<Void, Never>?
    nonisolated static let remoteRates: [Float] = [0.5, 0.75, 1, 1.25, 1.5, 2]
    enum Command: Sendable {
        case play, pause, toggle, stop, skipForward, skipBackward, next, previous
        case rate(Double), position(Double)
    }

    // The system supplies the event objects; the decoded commands need no system registration.
    init(commandTarget controller: any FlayerPlayerControlling,
         allowsCommand: @escaping @MainActor (any FlayerPlayerControlling) -> Bool = {
             ($0 as? PlaybackCoordinator)?.allowsSystemPlaybackCommand() ?? true
         }) {
        self.controller = controller
        self.allowsCommand = allowsCommand
    }

    public convenience init(controller: any FlayerPlayerControlling) {
        self.init(commandTarget: controller)
        let remote = MPRemoteCommandCenter.shared()
        add(remote.playCommand, .play)
        add(remote.pauseCommand, .pause)
        add(remote.togglePlayPauseCommand, .toggle)
        add(remote.stopCommand, .stop)
        add(remote.skipForwardCommand, .skipForward)
        add(remote.skipBackwardCommand, .skipBackward)
        add(remote.nextTrackCommand, .next)
        add(remote.previousTrackCommand, .previous)
        remote.changePlaybackRateCommand.supportedPlaybackRates = Self.remoteRates.map { NSNumber(value: $0) }
        let rateToken = remote.changePlaybackRateCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackRateCommandEvent, event.playbackRate > 0 else { return .commandFailed }
            self?.enqueue(.rate(Double(event.playbackRate)))
            return .success
        }
        registrations.append((remote.changePlaybackRateCommand, rateToken))
        let token = remote.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent, event.positionTime.isFinite else { return .commandFailed }
            self?.enqueue(.position(event.positionTime))
            return .success
        }
        registrations.append((remote.changePlaybackPositionCommand, token))
        if let queue = (controller as? PlaybackCoordinator)?.playlist {
            queueObservation = queue.objectWillChange.receive(on: RunLoop.main).sink { [weak self] _ in
                guard let self, self.active, let model = self.controller?.model else { return }
                self.updateNavigation(model: model)
            }
        }
        observe()
    }
    private func add(_ command: MPRemoteCommand, _ action: Command) {
        let token = command.addTarget { [weak self] _ in
            self?.enqueue(action)
            return .success
        }
        registrations.append((command, token))
    }

    /// A remote event can arrive off the main actor. Ask immediately before acting, not before the hop.
    @discardableResult
    nonisolated func enqueue(_ command: Command) -> Task<Void, Never> {
        Task { @MainActor [weak self] in
            guard let self, let controller = self.controller, self.allowsCommand(controller) else { return }
            switch command {
            case .play: controller.play()
            case .pause: controller.pause()
            case .toggle: controller.togglePlayPause()
            case .stop: controller.stop()
            case .skipForward: controller.seek(.relative(10))
            case .skipBackward: controller.seek(.relative(-10))
            case .next: controller.perform(.init(rawValue: "flayer.play.next"))
            case .previous: controller.perform(.init(rawValue: "flayer.play.previous"))
            case .rate(let value): controller.setRate(value)
            case .position(let value): controller.seek(.absolute(value))
            }
        }
    }
    private func observe() {
        guard active, let controller else { return }
        withObservationTracking {
            let model = controller.model
            updateNavigation(model: model)
            let item = (controller as? PlaybackCoordinator)?.item
            let stage = item?.stage
            guard let media = model.media else {
                clearArtwork()
                MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
                return
            }
            var info: [String: Any] = [MPMediaItemPropertyTitle: media.title,
                MPNowPlayingInfoPropertyElapsedPlaybackTime: model.position,
                MPNowPlayingInfoPropertyPlaybackRate: model.phase == .playing ? model.rate : 0,
                MPNowPlayingInfoPropertyIsLiveStream: media.isLive]
            if let duration = model.duration { info[MPMediaItemPropertyPlaybackDuration] = duration }
            if let subtitle = media.subtitle { info[MPMediaItemPropertyArtist] = subtitle }
            info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = 1.0
            if (stage == nil || stage == .loading || stage == .ready), !media.isLive, let source = media.sourceURL {
                requestArtwork(for: ArtworkItem(source: source, generation: item?.generation), duration: model.duration)
                if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
            } else {
                clearArtwork()
            }
            MPNowPlayingInfoCenter.default().nowPlayingInfo = info
            let playing = (controller as? PlaybackCoordinator)?.wantsPauseControl
                ?? model.phase.wantsPauseControl(userWantsPlayback: false)
            MPNowPlayingInfoCenter.default().playbackState = playing ? .playing : .paused
        } onChange: { [weak self] in Task { @MainActor in self?.observe() } }
    }
    /// A poster frame (or an audio file's cover, which FFmpeg decodes as its picture) for
    /// Control Center. Live streams have no stable frame and keep the app icon.
    private func requestArtwork(for item: ArtworkItem, duration: Double?) {
        guard item != artworkItem else { return }
        clearArtwork()
        artworkItem = item
        let seconds = duration.map { min(max($0 * 0.1, 0), 30) } ?? 0
        artworkTask = Task { @MainActor [weak self] in
            guard !Task.isCancelled, self?.isCurrentArtwork(item) == true,
                  let image = await self?.controller?.thumbnail(at: seconds, maxPixelWidth: 512),
                  let self, !Task.isCancelled, self.isCurrentArtwork(item) else { return }
            let picture = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
            self.artwork = MPMediaItemArtwork(boundsSize: picture.size) { _ in picture }
            if var info = MPNowPlayingInfoCenter.default().nowPlayingInfo { info[MPMediaItemPropertyArtwork] = self.artwork; MPNowPlayingInfoCenter.default().nowPlayingInfo = info }
        }
    }

    private func isCurrentArtwork(_ item: ArtworkItem) -> Bool {
        guard artworkItem == item else { return false }
        guard let playbackItem = (controller as? PlaybackCoordinator)?.item else { return controller != nil }
        return item.generation == playbackItem.generation && (playbackItem.stage == .loading || playbackItem.stage == .ready)
    }

    private func clearArtwork() {
        artworkTask?.cancel(); artworkTask = nil
        artworkItem = nil; artwork = nil
    }

    public func stop() {
        clearArtwork()
        active = false
        queueObservation?.cancel(); queueObservation = nil
        for (command, token) in registrations { command.removeTarget(token) }
        registrations.removeAll(); MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
    }
}

/// Uses Apple's system PiP. mpv keeps decoding audio/video; its GPU image is
/// downscaled/read back only while PiP is requested, then fed to a sample layer.
/// The normal player surface never uses this readback path.
@MainActor
public final class PlaybackPictureInPictureBridge: NSObject, AVPictureInPictureControllerDelegate, AVPictureInPictureSampleBufferPlaybackDelegate {
    private weak var owner: (any FlayerPlayerControlling)?
    private var picture: AVPictureInPictureController?
    private var frameTask: Task<Void, Never>?
    public let sampleLayer = AVSampleBufferDisplayLayer()
    private var targetSize = CGSize(width: 854, height: 480)
    public static var supported: Bool { AVPictureInPictureController.isPictureInPictureSupported() }
    public init(owner: any FlayerPlayerControlling) {
        self.owner = owner; super.init()
        sampleLayer.videoGravity = .resizeAspect
        var timebase: CMTimebase?
        CMTimebaseCreateWithSourceClock(allocator: kCFAllocatorDefault, sourceClock: CMClockGetHostTimeClock(), timebaseOut: &timebase)
        sampleLayer.controlTimebase = timebase
    }
    public func start(avLayer: AVPlayerLayer?, renderer: MPVRenderer?) async throws {
        guard Self.supported, let owner, owner.model.media != nil else {
            throw FlayerError(category: .unsupportedFormat, message: FL("当前设备或媒体不支持画中画"))
        }
        stop()
        let token = session
        itemGeneration = (owner as? PlaybackCoordinator)?.generation
        var active = false
        defer { if !active, session == token { stop() } }
        try check(token)
        if let avLayer { picture = AVPictureInPictureController(playerLayer: avLayer) }
        else if let renderer {
            // Establish a valid image format/aspect before AVKit creates its
            // host view; a zero-dimensional source can produce NaN geometry.
            let first = try await Task.detached(priority: .userInitiated) { try renderer.readFrame(width: 854, height: 480) }.value
            try check(token)
            sampleLayer.isHidden = false
            enqueue(first, position: owner.model.position, playing: owner.model.phase == .playing)
            picture = AVPictureInPictureController(contentSource: .init(sampleBufferDisplayLayer: sampleLayer, playbackDelegate: self))
            frameTask = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self, self.isCurrent(token), let owner = self.owner else { return }
                    let size = self.targetSize
                    let frame = await Task.detached(priority: .userInitiated) { try? renderer.readFrame(width: Int(size.width), height: Int(size.height)) }.value
                    guard !Task.isCancelled, self.isCurrent(token) else { return }
                    if let frame { self.enqueue(frame, position: owner.model.position, playing: owner.model.phase == .playing) }
                    do { try await Task.sleep(nanoseconds: 33_333_333) } catch { return }
                }
            }
        } else { throw FlayerError(category: .engineUnavailable, message: FL("当前显示面无法提供画中画帧")) }
        picture?.delegate = self
        for _ in 0..<100 {
            try check(token)
            if picture?.isPictureInPicturePossible == true {
                picture?.startPictureInPicture()
                for _ in 0..<150 {
                    try check(token)
                    if picture?.isPictureInPictureActive == true { active = true; return }
                    try await Task.sleep(nanoseconds: 20_000_000)
                }
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        try check(token)
        throw FlayerError(category: .unsupportedFormat, message: FL("系统暂时不能启动画中画，请确保播放器窗口可见且没有其它画中画会话"))
    }
    private var session: UInt64 = 0
    private var itemGeneration: UInt64?
    private func isCurrent(_ token: UInt64) -> Bool {
        guard session == token, let owner, owner.model.media != nil else { return false }
        guard let controller = owner as? PlaybackCoordinator else { return true }
        return controller.generation == itemGeneration && (controller.item.stage == .loading || controller.item.stage == .ready)
    }
    private func check(_ token: UInt64) throws {
        guard !Task.isCancelled, isCurrent(token) else { throw CancellationError() }
    }
    private func accepts(_ candidate: AVPictureInPictureController) -> Bool {
        picture === candidate && isCurrent(session)
    }
    private func invalidate() {
        session &+= 1
        itemGeneration = nil
        frameTask?.cancel(); frameTask = nil
        picture?.delegate = nil; picture = nil
        sampleLayer.flushAndRemoveImage(); sampleLayer.isHidden = true
    }
    public func stop() {
        let previous = picture
        invalidate()
        previous?.stopPictureInPicture()
    }
    public var isActive: Bool { isCurrent(session) && picture?.isPictureInPictureActive == true }
    private func enqueue(_ frame: MPVSoftwareFrame, position: Double, playing: Bool) {
        guard sampleLayer.isReadyForMoreMediaData else { return }
        var pixel: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:]]
        guard CVPixelBufferCreate(kCFAllocatorDefault, frame.width, frame.height, kCVPixelFormatType_32BGRA,
                                  attributes as CFDictionary, &pixel) == kCVReturnSuccess, let pixel else { return }
        CVPixelBufferLockBaseAddress(pixel, [])
        frame.rgba.withUnsafeBytes { bytes in
            var source = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: bytes.baseAddress!), height: vImagePixelCount(frame.height), width: vImagePixelCount(frame.width), rowBytes: frame.width * 4)
            var target = vImage_Buffer(data: CVPixelBufferGetBaseAddress(pixel)!, height: vImagePixelCount(frame.height), width: vImagePixelCount(frame.width), rowBytes: CVPixelBufferGetBytesPerRow(pixel))
            let order: [UInt8] = [2,1,0,3]
            _ = vImagePermuteChannels_ARGB8888(&source, &target, order, vImage_Flags(kvImageNoFlags))
        }
        CVPixelBufferUnlockBaseAddress(pixel, [])
        frame.encoding.tag(pixel)
        var description: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixel, formatDescriptionOut: &description) == noErr, let description else { return }
        let timestamp = CMTime(seconds: max(0, position), preferredTimescale: 600)
        if let clock = sampleLayer.controlTimebase { CMTimebaseSetTime(clock, time: timestamp); CMTimebaseSetRate(clock, rate: playing ? 1 : 0) }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30), presentationTimeStamp: timestamp, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixel, formatDescription: description, sampleTiming: &timing, sampleBufferOut: &sample) == noErr, let sample else { return }
        if sampleLayer.status == .failed { sampleLayer.flush() }
        sampleLayer.enqueue(sample)
        picture?.invalidatePlaybackState()
    }
    public func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, setPlaying playing: Bool) {
        guard accepts(pictureInPictureController) else { return }
        if playing { owner?.play() } else { owner?.pause() }
    }
    public func pictureInPictureControllerTimeRangeForPlayback(_ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        guard accepts(pictureInPictureController), let owner else { return .invalid }
        return .init(start: .zero, duration: owner.model.duration.map { CMTime(seconds: $0, preferredTimescale: 600) } ?? .positiveInfinity)
    }
    public func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool {
        !accepts(pictureInPictureController) || owner?.model.phase != .playing
    }
    public func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {
        guard accepts(pictureInPictureController) else { return }
        targetSize = CGSize(width: max(16,min(1280,Int(newRenderSize.width))), height: max(16,min(720,Int(newRenderSize.height))))
    }
    public func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, skipByInterval skipInterval: CMTime, completion: @escaping () -> Void) {
        guard accepts(pictureInPictureController), let owner, owner.model.capabilities.canSeek, skipInterval.seconds.isFinite else { completion(); return }
        let token = session
        let target = max(0, owner.model.position + skipInterval.seconds)
        owner.seek(.absolute(target))
        Task { @MainActor in
            defer { completion() }
            for _ in 0..<100 {
                guard !Task.isCancelled, isCurrent(token) else { return }
                if abs(owner.model.position - target) < 0.5 { break }
                do { try await Task.sleep(nanoseconds: 20_000_000) } catch { return }
            }
            guard isCurrent(token) else { return }
            if let clock = sampleLayer.controlTimebase { CMTimebaseSetTime(clock, time: CMTime(seconds: owner.model.position, preferredTimescale: 600)) }
        }
    }
    public func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        guard accepts(pictureInPictureController) else { return }
        invalidate()
    }
}
