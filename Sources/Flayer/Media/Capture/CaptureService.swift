//
//  CaptureService.swift
//  Flayer
//
//  Port of the classic capture features:
//  * snapshot (Ctrl+E / ID_CAPTURE): AVPlayerItemVideoOutput -> CGImage -> PNG/JPEG
//  * video / audio recording: AVAssetWriter producing MP4/MOV/M4A
//  * screen capture: ScreenCaptureKit screenshot (SCScreenshotManager) and
//    screen recording (SCStream) with system audio + optional microphone
//
//  Recording architecture and platform notes
//  -----------------------------------------
//  * Snapshot uses AVPlayerItemVideoOutput exactly like the classic frame grab,
//    with an AVAssetImageGenerator fallback for paused / non-video-output assets.
//  * Player recording uses AVAssetReader -> AVAssetWriter for the segment
//    [current playback position, stop position]. Reason: AVFoundation on macOS
//    has no public audio output object for an AVPlayerItem (the iOS-era
//    AVPlayerItemAudioOutput class does not exist in the macOS SDK), so the only
//    way to get A/V in sync into a file is to read the source asset. The segment
//    recorder therefore re-encodes the source exactly like the classic
//    "capture video" (which also buffers the decoded stream), honours
//    settings.videoBitRate / videoFormat / includeAudio, and supports audio-only.
//  * For assets that cannot be read (live network streams) we fall back to a
//    real-time AVPlayerItemVideoOutput recorder; that path records video only
//    because the OS does not expose the player's decoded audio. This limitation
//    is documented in REPORT.md.
//  * Screen capture uses ScreenCaptureKit (macOS 14): SCScreenshotManager for
//    stills and SCStream for recording (system audio through capturesAudio,
//    microphone through AVCaptureAudioDataOutput). Both require TCC consent;
//    the app bundle must declare NSScreenCaptureUsageDescription (screen
//    recording is normally granted via the system prompt) and
//    NSMicrophoneUsageDescription when microphone capture is enabled.
//

import Foundation
@preconcurrency import AVFoundation
import ScreenCaptureKit
import CoreImage
import CoreGraphics
import CoreMedia
import CoreVideo
import ImageIO
import UniformTypeIdentifiers
import AppKit
import Combine

// MARK: - Errors

public enum CaptureError: LocalizedError, Equatable {
    case noCurrentItem
    case noVideoTrack
    case noAudioTrack
    case unsupportedFormat(String)
    case cannotCreateWriter(String)
    case writerFailed(String)
    case readerFailed(String)
    case pixelBufferUnavailable
    case imageConversionFailed
    case screenCaptureDenied
    case screenCaptureUnavailable(String)
    case microphoneDenied
    case recordingInProgress
    case notRecording
    case outputDirectoryUnavailable(String)

    public var errorDescription: String? {
        switch self {
        case .noCurrentItem: return FL("没有可截取的媒体，请先打开一个文件")
        case .noVideoTrack: return FL("当前媒体没有视频画面")
        case .noAudioTrack: return FL("当前媒体没有音轨")
        case let .unsupportedFormat(format): return FL("不支持的截取格式：\(format)")
        case let .cannotCreateWriter(reason): return FL("无法创建输出文件：\(reason)")
        case let .writerFailed(reason): return FL("写入输出文件失败：\(reason)")
        case let .readerFailed(reason): return FL("读取媒体失败：\(reason)")
        case .pixelBufferUnavailable: return FL("还没有解码出画面，请稍后再试")
        case .imageConversionFailed: return FL("无法转换当前画面")
        case .screenCaptureDenied: return FL("没有屏幕录制权限：请在“系统设置 › 隐私与安全性 › 屏幕与系统录音”中允许 Flayer")
        case let .screenCaptureUnavailable(reason): return FL("屏幕采集不可用：\(reason)")
        case .microphoneDenied: return FL("没有麦克风权限：请在“系统设置 › 隐私与安全性 › 麦克风”中允许 Flayer")
        case .recordingInProgress: return FL("已经在录制中")
        case .notRecording: return FL("当前没有在录制")
        case let .outputDirectoryUnavailable(path): return FL("无法创建输出文件夹：\(path)")
        }
    }
}

// MARK: - Output helpers

private enum CaptureOutput {
    static func directory(for folder: String) throws -> URL {
        let expanded = (folder as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            throw CaptureError.outputDirectoryUnavailable(url.path)
        }
        return url
    }

    static func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss-SSS"
        return formatter.string(from: Date())
    }

    static func fileType(for format: String, audioOnly: Bool) -> (AVFileType, String)? {
        let lowered = format.lowercased()
        if audioOnly {
            switch lowered {
            case "m4a", "mp4", "aac", "": return (.m4a, "m4a")
            case "caf": return (.caf, "caf")
            default: return nil
            }
        }
        switch lowered {
        case "mp4", "": return (.mp4, "mp4")
        case "mov", "qt": return (.mov, "mov")
        case "m4v": return (.m4v, "m4v")
        default: return nil
        }
    }

    static func imageFormat(for format: String) -> (UTType, String) {
        switch format.lowercased() {
        case "jpg", "jpeg": return (.jpeg, "jpg")
        case "tiff", "tif": return (.tiff, "tiff")
        case "heic", "heif": return (.heic, "heic")
        case "bmp": return (.bmp, "bmp")
        default: return (.png, "png")
        }
    }

    static func writePNGorJPEG(image: CGImage, settings: CaptureSettings) throws -> URL {
        let dir = try directory(for: settings.snapshotFolder)
        let (type, ext) = imageFormat(for: settings.snapshotFormat)
        let url = dir.appendingPathComponent("Snapshot_" + timestamp() + "-" + UUID().uuidString + "." + ext)
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else {
            throw CaptureError.unsupportedFormat(settings.snapshotFormat)
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw CaptureError.imageConversionFailed
        }
        return url
    }

}

/// Kept separate from file output so pixel conversion remains independently testable. CIContext is
/// thread-safe, expensive to construct and lazily shared. Preserve the original sRGB working space.
enum CaptureFrameConverter {
    private static let context = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB) as Any])
    static func cgImage(from pixelBuffer: CVPixelBuffer) throws -> CGImage {
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        guard let image = context.createCGImage(ciImage, from: ciImage.extent) else {
            throw CaptureError.imageConversionFailed
        }
        return image
    }
}

// MARK: - Segment recorder (player -> file)

/// Reads the source asset segment starting at the current playback position and
/// re-encodes it into the requested container. Used for both video+audio and
/// audio-only capture.
private final class PlayerSegmentRecorder: @unchecked Sendable {
    let outputURL: URL
    private let asset: AVAsset
    private weak var player: AVPlayer?
    private let settings: CaptureSettings
    private let startTime: CMTime
    private let audioOnly: Bool
    private let queue = DispatchQueue(label: "app.flayer.capture.segment", qos: .userInitiated)
    private let lock = NSLock()

    private var reader: AVAssetReader?
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var videoOutput: AVAssetReaderTrackOutput?
    private var audioOutput: AVAssetReaderTrackOutput?

    private var cancelled = false
    private var stopTime: CMTime = .positiveInfinity
    private var finalResult: Result<URL, Error>?
    private var waiters: [CheckedContinuation<URL, Error>] = []
    private var hasStarted = false

    init(player: AVPlayer, settings: CaptureSettings, audioOnly: Bool) throws {
        guard let item = player.currentItem else { throw CaptureError.noCurrentItem }
        self.asset = item.asset
        self.player = player
        self.settings = settings
        self.audioOnly = audioOnly
        self.startTime = player.currentTime()

        let fileInfo = CaptureOutput.fileType(for: settings.videoFormat, audioOnly: audioOnly)
        guard let (fileType, ext) = fileInfo else {
            throw CaptureError.unsupportedFormat(settings.videoFormat)
        }
        let folder = audioOnly ? settings.videoFolder : settings.videoFolder
        let dir = try CaptureOutput.directory(for: folder)
        let name = (audioOnly ? "Audio_" : "Record_") + CaptureOutput.timestamp() + "-" + UUID().uuidString + "." + ext
        let url = dir.appendingPathComponent(name)
        self.outputURL = url

        let audioTracks = asset.tracks(withMediaType: .audio)
        let videoTracks = asset.tracks(withMediaType: .video)
        if audioOnly {
            guard !audioTracks.isEmpty else { throw CaptureError.noAudioTrack }
        }
        if !audioOnly && videoTracks.isEmpty {
            throw CaptureError.noVideoTrack
        }
        if settings.includeAudio && audioTracks.isEmpty && !audioOnly {
            // Recording video only is still valid; noted in the diagnostics log.
        }

        // Writer
        do {
            let writer = try AVAssetWriter(outputURL: url, fileType: fileType)
            writer.shouldOptimizeForNetworkUse = true

            if !audioOnly, let videoTrack = videoTracks.first {
                // Natural dimensions + preferredTransform: AVAssetReader delivers
                // frames in natural orientation, the writer applies the transform.
                let natural = videoTrack.naturalSize
                var width = Int(abs(natural.width).rounded())
                var height = Int(abs(natural.height).rounded())
                width -= width % 2
                height -= height % 2
                guard width > 0, height > 0 else { throw CaptureError.cannotCreateWriter("invalid video dimensions") }
                let videoSettings: [String: Any] = [
                    AVVideoCodecKey: AVVideoCodecType.h264,
                    AVVideoWidthKey: width,
                    AVVideoHeightKey: height,
                    AVVideoCompressionPropertiesKey: [
                        AVVideoAverageBitRateKey: max(500_000, settings.videoBitRate),
                        AVVideoMaxKeyFrameIntervalKey: max(1, settings.recordingFPS * 2),
                        AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                    ],
                ]
                let input = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
                input.expectsMediaDataInRealTime = false
                input.transform = videoTrack.preferredTransform
                if writer.canAdd(input) { writer.add(input); self.videoInput = input }
            }

            if (settings.includeAudio || audioOnly), !audioTracks.isEmpty {
                let audioSettings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVNumberOfChannelsKey: 2,
                    AVSampleRateKey: 48000,
                    AVEncoderBitRateKey: 128_000,
                ]
                let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
                input.expectsMediaDataInRealTime = false
                if writer.canAdd(input) { writer.add(input); self.audioInput = input }
            }
            guard self.videoInput != nil || self.audioInput != nil else {
                throw CaptureError.cannotCreateWriter("no writable tracks")
            }
            self.writer = writer
        } catch let error as CaptureError {
            throw error
        } catch {
            throw CaptureError.cannotCreateWriter(error.localizedDescription)
        }

        // Reader
        do {
            let reader = try AVAssetReader(asset: asset)
            let duration: CMTime
            let assetDuration = asset.duration
            if assetDuration.isNumeric, CMTimeCompare(assetDuration, startTime) > 0 {
                duration = CMTimeSubtract(assetDuration, startTime)
            } else {
                duration = .positiveInfinity
            }
            reader.timeRange = CMTimeRange(start: startTime, duration: duration)

            if !audioOnly, let videoTrack = videoTracks.first {
                let output = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                ])
                output.alwaysCopiesSampleData = false
                if reader.canAdd(output) { reader.add(output); self.videoOutput = output }
            }
            if (settings.includeAudio || audioOnly), let audioTrack = audioTracks.first {
                let output = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsNonInterleaved: false,
                ])
                output.alwaysCopiesSampleData = false
                if reader.canAdd(output) { reader.add(output); self.audioOutput = output }
            }
            guard self.videoOutput != nil || self.audioOutput != nil else {
                throw CaptureError.cannotCreateWriter("no readable tracks")
            }
            self.reader = reader
        } catch let error as CaptureError {
            throw error
        } catch {
            throw CaptureError.readerFailed(error.localizedDescription)
        }
    }

    /// Starts the reader/writer pump on a background queue.
    func start() throws {
        guard !hasStarted, let writer, let reader else {
            throw CaptureError.cannotCreateWriter("recorder already started")
        }
        guard writer.startWriting() else {
            throw CaptureError.writerFailed(writer.error?.localizedDescription ?? "startWriting returned false")
        }
        guard reader.startReading() else {
            writer.cancelWriting()
            throw CaptureError.readerFailed(reader.error?.localizedDescription ?? "startReading returned false")
        }
        writer.startSession(atSourceTime: startTime)
        hasStarted = true
        queue.async { [weak self] in
            self?.pump()
        }
    }

    /// Requests the end of the recording at the given source time and waits for
    /// the writer to finish. Returns the output URL.
    func finish(at time: CMTime) async throws -> URL {
        if let result = requestFinish(at: time) {
            return try result.get()
        }
        return try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if let result = finalResult {
                lock.unlock()
                continuation.resume(with: result)
                return
            }
            waiters.append(continuation)
            lock.unlock()
        }
    }

    /// Synchronous part of finish(at:) so the async function never touches the
    /// lock directly (Swift 6 async-lock diagnostic).
    private func requestFinish(at time: CMTime) -> Result<URL, Error>? {
        lock.lock()
        defer { lock.unlock() }
        if time.isNumeric { stopTime = time }
        return finalResult
    }

    private func complete(_ result: Result<URL, Error>) {
        lock.lock()
        if finalResult != nil {
            lock.unlock()
            return
        }
        finalResult = result
        let pending = waiters
        waiters = []
        lock.unlock()
        for waiter in pending { waiter.resume(with: result) }
    }

    /// The partial file goes right away; the pump cancels the writer when it next checks.
    func cancel() {
        lock.lock(); cancelled = true; lock.unlock()
        try? FileManager.default.removeItem(at: outputURL)
    }
    private func isCancelled() -> Bool {
        lock.lock(); defer { lock.unlock() }; return cancelled
    }

    private func pump() {
        guard let reader, let writer else {
            complete(.failure(CaptureError.cannotCreateWriter("recorder not configured")))
            return
        }
        var pendingVideo: CMSampleBuffer?
        var pendingAudio: CMSampleBuffer?
        // A track is done once its reader output is exhausted or its next sample reaches the
        // stop time, and its writer input is marked finished right away: the writer holds one
        // input back until the other catches up, so an open input with no more data coming
        // would stall the other one for good.
        var videoDone = false, audioDone = false
        func end(video: Bool) {
            if video, !videoDone { videoDone = true; pendingVideo = nil; videoInput?.markAsFinished() }
            if !video, !audioDone { audioDone = true; pendingAudio = nil; audioInput?.markAsFinished() }
        }
        /// When the writer first refused every pending sample in a row.
        var refusedSince: TimeInterval?
        do {
            while true {
                if isCancelled() { throw CancellationError() }
                if !videoDone, pendingVideo == nil {
                    pendingVideo = videoOutput?.copyNextSampleBuffer()
                    if pendingVideo == nil { end(video: true) }
                }
                if !audioDone, pendingAudio == nil {
                    pendingAudio = audioOutput?.copyNextSampleBuffer()
                    if pendingAudio == nil { end(video: false) }
                }
                if reader.status == .failed || reader.status == .cancelled {
                    throw reader.error ?? CaptureError.readerFailed("reader stopped")
                }
                let limit = currentStopTime()
                if !limit.isPositiveInfinity {
                    if let sample = pendingVideo, CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(sample), limit) >= 0 { end(video: true) }
                    if let sample = pendingAudio, CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(sample), limit) >= 0 { end(video: false) }
                }
                let videoPTS = pendingVideo.map { CMSampleBufferGetPresentationTimeStamp($0) }
                let audioPTS = pendingAudio.map { CMSampleBufferGetPresentationTimeStamp($0) }
                if videoPTS == nil && audioPTS == nil { break }

                let useVideo: Bool
                switch (videoPTS, audioPTS) {
                case let (video?, audio?): useVideo = CMTimeCompare(video, audio) <= 0
                case (_?, nil): useVideo = true
                case (nil, _?): useVideo = false
                case (nil, nil): useVideo = false
                }

                // While following playback, nothing ahead of the player is written.
                var playback = CMTime.positiveInfinity
                if limit.isPositiveInfinity {
                    guard let player else { throw CancellationError() }
                    playback = player.currentTime()
                    let nextPTS = useVideo ? (videoPTS ?? .zero) : (audioPTS ?? .zero)
                    if !playback.isNumeric || CMTimeCompare(nextPTS, playback) > 0 {
                        refusedSince = nil
                        Thread.sleep(forTimeInterval: 0.005)
                        continue
                    }
                }

                // The earlier sample first; when the writer is not ready for it, the other
                // track's sample, so that neither input waits on the other.
                var appended = false
                for video in [useVideo, !useVideo] {
                    guard let sample = video ? pendingVideo : pendingAudio else { continue }
                    if video != useVideo, CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(sample), playback) > 0 { continue }
                    guard let input = video ? videoInput : audioInput else {
                        // Output that is not writable: drop it to avoid a stall.
                        if video { pendingVideo = nil } else { pendingAudio = nil }
                        appended = true
                        break
                    }
                    guard input.isReadyForMoreMediaData else { continue }
                    if !input.append(sample) { throw writer.error ?? CaptureError.writerFailed(video ? "video append failed" : "audio append failed") }
                    if video { pendingVideo = nil } else { pendingAudio = nil }
                    appended = true
                    break
                }
                if appended {
                    refusedSince = nil
                    continue
                }
                let now = ProcessInfo.processInfo.systemUptime
                if now - (refusedSince ?? now) > 10 { throw CaptureError.writerFailed("the writer stopped accepting samples") }
                if refusedSince == nil { refusedSince = now }
                Thread.sleep(forTimeInterval: 0.001)
            }
            reader.cancelReading()
            finishWriting(writer: writer)
        } catch {
            reader.cancelReading()
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: outputURL)
            complete(.failure(error))
        }
    }

    private func currentStopTime() -> CMTime {
        lock.lock()
        let value = stopTime
        lock.unlock()
        return value
    }

    private func finishWriting(writer: AVAssetWriter) {
        let url = outputURL
        writer.finishWriting { [weak self] in
            guard let self else { return }
            if self.isCancelled() {
                try? FileManager.default.removeItem(at: url)
                self.complete(.failure(CancellationError()))
            } else if writer.status == .completed {
                self.complete(.success(url))
            } else {
                try? FileManager.default.removeItem(at: url)
                self.complete(.failure(CaptureError.writerFailed(writer.error?.localizedDescription ?? "unknown writer error")))
            }
        }
    }
}

// MARK: - Real-time video recorder (live stream fallback)

/// Fallback recorder for assets that cannot be read back (live network streams).
/// Pulls frames from AVPlayerItemVideoOutput at the configured FPS. Audio is not
/// available on this path (see file header).
private final class RealtimeVideoRecorder: @unchecked Sendable {
    let outputURL: URL
    private let player: AVPlayer
    private let settings: CaptureSettings
    private let output: AVPlayerItemVideoOutput
    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let queue = DispatchQueue(label: "app.flayer.capture.realtime", qos: .userInitiated)
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var sessionStarted = false
    private var finalResult: Result<URL, Error>?
    private var waiters: [CheckedContinuation<URL, Error>] = []

    init(player: AVPlayer, item: AVPlayerItem, output: AVPlayerItemVideoOutput, settings: CaptureSettings) throws {
        guard let (fileType, ext) = CaptureOutput.fileType(for: settings.videoFormat, audioOnly: false) else {
            throw CaptureError.unsupportedFormat(settings.videoFormat)
        }
        let dir = try CaptureOutput.directory(for: settings.videoFolder)
        let url = dir.appendingPathComponent("Record_" + CaptureOutput.timestamp() + "-" + UUID().uuidString + "." + ext)
        self.outputURL = url
        self.player = player
        self.settings = settings
        self.output = output

        let track = item.asset.tracks(withMediaType: .video).first
        var width = Int(abs((track?.naturalSize.width ?? item.presentationSize.width)).rounded())
        var height = Int(abs((track?.naturalSize.height ?? item.presentationSize.height)).rounded())
        if width <= 0 || height <= 0 {
            width = 1280
            height = 720
        }
        width -= width % 2
        height -= height % 2
        let writer = try AVAssetWriter(outputURL: url, fileType: fileType)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: max(500_000, settings.videoBitRate),
                AVVideoMaxKeyFrameIntervalKey: max(1, settings.recordingFPS * 2),
            ],
        ])
        input.expectsMediaDataInRealTime = true
        if let track { input.transform = track.preferredTransform }
        guard writer.canAdd(input) else {
            throw CaptureError.cannotCreateWriter("video input rejected")
        }
        writer.add(input)
        try? FileManager.default.removeItem(at: url)
        self.writer = writer
        self.videoInput = input
    }

    func start() throws {
        guard writer.startWriting() else {
            throw CaptureError.writerFailed(writer.error?.localizedDescription ?? "startWriting returned false")
        }
        let interval = 1.0 / Double(max(1, settings.recordingFPS))
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: interval)
        timer.setEventHandler { [weak self] in
            self?.captureFrame()
        }
        self.timer = timer
        timer.resume()
    }

    private func captureFrame() {
        let itemTime = player.currentTime()
        guard output.hasNewPixelBuffer(forItemTime: itemTime) else { return }
        var displayTime = CMTime.zero
        guard let pixelBuffer = output.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: &displayTime) else { return }
        let pts = displayTime.isNumeric && displayTime.isValid ? displayTime : itemTime
        if !sessionStarted {
            sessionStarted = true
            writer.startSession(atSourceTime: pts)
        }
        guard videoInput.isReadyForMoreMediaData else { return }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(max(1, settings.recordingFPS))),
                                        presentationTimeStamp: pts,
                                        decodeTimeStamp: .invalid)
        var sampleBuffer: CMSampleBuffer?
        var formatDescription: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
                                                     imageBuffer: pixelBuffer,
                                                     formatDescriptionOut: &formatDescription)
        guard let formatDescription else { return }
        CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault,
                                                 imageBuffer: pixelBuffer,
                                                 formatDescription: formatDescription,
                                                 sampleTiming: &timing,
                                                 sampleBufferOut: &sampleBuffer)
        guard let sampleBuffer else { return }
        _ = videoInput.append(sampleBuffer)
    }

    func stop() async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                self.timer?.cancel(); self.timer = nil
                self.videoInput.markAsFinished()
                self.writer.finishWriting {
                    if self.writer.status == .completed { continuation.resume(returning: self.outputURL) }
                    else {
                        try? FileManager.default.removeItem(at: self.outputURL)
                        continuation.resume(throwing: CaptureError.writerFailed(self.writer.error?.localizedDescription ?? "unknown writer error"))
                    }
                }
            }
        }
    }
}

// MARK: - Screen recorder

/// ScreenCaptureKit based screen recording: SCStream video + system audio, with
/// optional microphone track mixed into the same AVAssetWriter.
private final class ScreenRecorder: NSObject, SCStreamOutput, SCStreamDelegate, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    let outputURL: URL
    private let settings: CaptureSettings
    private let display: SCDisplay
    private let includeMicrophone: Bool
    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let audioInput: AVAssetWriterInput?
    private let queue = DispatchQueue(label: "app.flayer.capture.screen", qos: .userInitiated)
    private var stream: SCStream?
    private var captureSession: AVCaptureSession?
    private var sessionStarted = false
    private var isStopping = false
    private var configuration = SCStreamConfiguration()

    init(settings: CaptureSettings, display: SCDisplay, includeMicrophone: Bool) throws {
        guard let (fileType, ext) = CaptureOutput.fileType(for: settings.videoFormat, audioOnly: false) else {
            throw CaptureError.unsupportedFormat(settings.videoFormat)
        }
        let dir = try CaptureOutput.directory(for: settings.videoFolder)
        let url = dir.appendingPathComponent("Screen_" + CaptureOutput.timestamp() + "-" + UUID().uuidString + "." + ext)
        self.outputURL = url
        self.settings = settings
        self.display = display
        self.includeMicrophone = includeMicrophone

        let pixelWidth = max(2, Int(CGDisplayPixelsWide(display.displayID)) & ~1)
        let pixelHeight = max(2, Int(CGDisplayPixelsHigh(display.displayID)) & ~1)

        let writer = try AVAssetWriter(outputURL: url, fileType: fileType)
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: pixelWidth,
            AVVideoHeightKey: pixelHeight,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: max(1_000_000, settings.videoBitRate),
                AVVideoMaxKeyFrameIntervalKey: max(1, settings.recordingFPS * 2),
            ],
        ])
        videoInput.expectsMediaDataInRealTime = true
        guard writer.canAdd(videoInput) else {
            throw CaptureError.cannotCreateWriter("screen video input rejected")
        }
        writer.add(videoInput)

        var audioInput: AVAssetWriterInput?
        if settings.screenCaptureAudio || includeMicrophone {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVNumberOfChannelsKey: 2,
                AVSampleRateKey: 48000,
                AVEncoderBitRateKey: 128_000,
            ])
            input.expectsMediaDataInRealTime = true
            if writer.canAdd(input) {
                writer.add(input)
                audioInput = input
            }
        }
        try? FileManager.default.removeItem(at: url)
        self.writer = writer
        self.videoInput = videoInput
        self.audioInput = audioInput
        super.init()
    }

    func start() async throws {
        try await Self.ensureScreenCapturePermission()

        let pixelWidth = Int(CGDisplayPixelsWide(display.displayID))
        let pixelHeight = Int(CGDisplayPixelsHigh(display.displayID))
        let config = SCStreamConfiguration()
        config.width = max(2, (pixelWidth & ~1))
        config.height = max(2, (pixelHeight & ~1))
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, settings.recordingFPS)))
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = true
        config.queueDepth = 6
        if settings.screenCaptureAudio {
            config.capturesAudio = true
            config.excludesCurrentProcessAudio = true
            config.sampleRate = 48000
            config.channelCount = 2
        }
        self.configuration = config

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        if settings.screenCaptureAudio {
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        }
        guard writer.startWriting() else {
            throw CaptureError.writerFailed(writer.error?.localizedDescription ?? "startWriting returned false")
        }
        try await stream.startCapture()
        self.stream = stream

        if includeMicrophone {
            try await startMicrophone()
        }
    }

    private func startMicrophone() async throws {
        let granted = await AVCaptureDevice.requestAccess(for: .audio)
        guard granted else { throw CaptureError.microphoneDenied }
        guard let device = AVCaptureDevice.default(for: .audio) else {
            throw CaptureError.screenCaptureUnavailable("no microphone available")
        }
        let session = AVCaptureSession()
        session.beginConfiguration()
        let input: AVCaptureDeviceInput
        do {
            input = try AVCaptureDeviceInput(device: device)
        } catch {
            throw CaptureError.screenCaptureUnavailable("microphone input failed: \(error.localizedDescription)")
        }
        if session.canAddInput(input) { session.addInput(input) }
        let output = AVCaptureAudioDataOutput()
        output.setSampleBufferDelegate(self, queue: queue)
        if session.canAddOutput(output) { session.addOutput(output) }
        session.commitConfiguration()
        self.captureSession = session
        let capturedSession = session
        DispatchQueue.global(qos: .userInitiated).async {
            capturedSession.startRunning()
        }
    }

    func stop() async throws -> URL {
        isStopping = true
        if let stream {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                stream.stopCapture { _ in continuation.resume() }
            }
        }
        if let session = captureSession {
            let capturedSession = session
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    capturedSession.stopRunning()
                    continuation.resume()
                }
            }
        }
        captureSession = nil
        videoInput.markAsFinished()
        audioInput?.markAsFinished()
        let url = outputURL
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writer.finishWriting { continuation.resume() }
        }
        if writer.status == .completed {
            return url
        }
        try? FileManager.default.removeItem(at: url)
        throw CaptureError.writerFailed(writer.error?.localizedDescription ?? "unknown writer error")
    }

    private func startSessionIfNeeded(pts: CMTime) {
        guard !sessionStarted else { return }
        sessionStarted = true
        writer.startSession(atSourceTime: pts)
    }

    // MARK: SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard !isStopping, CMSampleBufferDataIsReady(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        startSessionIfNeeded(pts: pts)
        switch type {
        case .screen:
            guard videoInput.isReadyForMoreMediaData else { return }
            if !videoInput.append(sampleBuffer) {
                Log.capture.error("ScreenRecorder: video append failed")
            }
        case .audio:
            guard let audioInput, audioInput.isReadyForMoreMediaData else { return }
            if !audioInput.append(sampleBuffer) {
                Log.capture.error("ScreenRecorder: audio append failed")
            }
        default:
            break
        }
    }

    // MARK: SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Log.capture.error("ScreenRecorder: stream stopped with error \(error.localizedDescription, privacy: .public)")
        audioInput?.markAsFinished()
        videoInput.markAsFinished()
        writer.finishWriting { [outputURL] in
            _ = outputURL
        }
    }

    // MARK: Microphone

    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard !isStopping, let audioInput, CMSampleBufferDataIsReady(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        startSessionIfNeeded(pts: pts)
        if audioInput.isReadyForMoreMediaData {
            _ = audioInput.append(sampleBuffer)
        }
    }

    static func ensureScreenCapturePermission() async throws {
        if CGPreflightScreenCaptureAccess() { return }
        if CGRequestScreenCaptureAccess() { return }
        throw CaptureError.screenCaptureDenied
    }
}

// MARK: - CaptureService

/// Observable capture service used by AppState (snapshot, player recording,
/// screen capture). All public entry points are nil-safe like the rest of the
/// media layer so AppState can call them from settings observers.
@MainActor
public final class CaptureService: ObservableObject {
    // MARK: Published state

    @Published public private(set) var isRecording: Bool = false
    @Published public private(set) var isScreenRecording: Bool = false
    @Published public private(set) var lastOutputURL: URL?
    @Published public private(set) var lastSnapshotURL: URL?
    @Published public private(set) var lastError: String?
    @Published public private(set) var recordingStartedAt: Date?

    // MARK: Private state

    private var segmentRecorder: PlayerSegmentRecorder?
    private var realtimeRecorder: RealtimeVideoRecorder?
    private var screenRecorder: ScreenRecorder?
    private var videoOutputs: [ObjectIdentifier: AVPlayerItemVideoOutput] = [:]

    public init() {}

    // MARK: Snapshot

    /// Captures the current frame of an AVPlayer as PNG/JPEG/TIFF/HEIC.
    /// Uses AVPlayerItemVideoOutput first (live frames included) and falls back
    /// to AVAssetImageGenerator for paused assets.
    public func snapshot(from player: AVPlayer, settings: CaptureSettings) async throws -> URL {
        guard let item = player.currentItem else { throw CaptureError.noCurrentItem }
        let image = try await captureCurrentImage(from: player, item: item)
        let url = try CaptureOutput.writePNGorJPEG(image: image, settings: settings)
        lastSnapshotURL = url
        lastOutputURL = url
        Log.capture.info("Snapshot saved: \(url.path, privacy: .private)")
        return url
    }

    /// Snapshot for an explicit player item (convenience used by tests).
    public func snapshot(from item: AVPlayerItem?, settings: CaptureSettings) async throws -> URL {
        guard let item else { throw CaptureError.noCurrentItem }
        let image = try await captureCurrentImage(from: nil, item: item)
        let url = try CaptureOutput.writePNGorJPEG(image: image, settings: settings)
        lastSnapshotURL = url
        lastOutputURL = url
        return url
    }

    private func captureCurrentImage(from player: AVPlayer?, item: AVPlayerItem) async throws -> CGImage {
        let time = player?.currentTime() ?? item.currentTime()
        if let output = pixelOutput(for: item) {
            let deadline = Date().addingTimeInterval(0.8)
            while Date() < deadline {
                if output.hasNewPixelBuffer(forItemTime: time) {
                    var displayTime = CMTime.zero
                    if let pixelBuffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: &displayTime) {
                        return try CaptureFrameConverter.cgImage(from: pixelBuffer)
                    }
                }
                if player?.rate == 0 { break }
                try? await Task.sleep(nanoseconds: 25_000_000)
            }
        }
        let generator = AVAssetImageGenerator(asset: item.asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.2, preferredTimescale: 600)
        do {
            let result = try await generator.image(at: time)
            return result.image
        } catch {
            throw CaptureError.pixelBufferUnavailable
        }
    }

    public func clearSnapshotOutput(from item: AVPlayerItem?) {
        if let item, let output = videoOutputs.removeValue(forKey: ObjectIdentifier(item)) { item.remove(output) }
        videoOutputs.removeAll()
    }

    private func pixelOutput(for item: AVPlayerItem) -> AVPlayerItemVideoOutput? {
        let key = ObjectIdentifier(item)
        if let cached = videoOutputs[key] { return cached }
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
        ]
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: attributes)
        item.add(output)
        videoOutputs[key] = output
        return output
    }

    // MARK: Player recording

    /// Starts recording the current media segment (video + audio, or video only
    /// when the asset has no audio track) into the configured folder/container.
    public func startRecording(player: AVPlayer, settings: CaptureSettings) throws {
        guard !isRecording else { throw CaptureError.recordingInProgress }
        guard let item = player.currentItem else { throw CaptureError.noCurrentItem }
        lastError = nil
        do {
            let recorder = try PlayerSegmentRecorder(player: player, settings: settings, audioOnly: false)
            try recorder.start()
            segmentRecorder = recorder
            activePlayer = player
            recordingStartedAt = Date()
            isRecording = true
            Log.capture.info("Recording started: \(recorder.outputURL.path, privacy: .public)")
        } catch {
            // Fall back to real-time video-only capture for live streams.
            if Self.isLiveStream(item), let output = pixelOutput(for: item) {
                let recorder = try RealtimeVideoRecorder(player: player, item: item, output: output, settings: settings)
                try recorder.start()
                realtimeRecorder = recorder
                activePlayer = player
                recordingStartedAt = Date()
                isRecording = true
                lastError = "Live stream: recording video only (system audio capture unavailable for streams)"
                Log.capture.info("Realtime recording started: \(recorder.outputURL.path, privacy: .public)")
                return
            }
            lastError = error.localizedDescription
            throw error
        }
    }

    /// Starts an audio-only recording of the current media segment (M4A).
    public func startAudioRecording(player: AVPlayer, settings: CaptureSettings) throws {
        guard !isRecording else { throw CaptureError.recordingInProgress }
        lastError = nil
        do {
            let recorder = try PlayerSegmentRecorder(player: player, settings: settings, audioOnly: true)
            try recorder.start()
            segmentRecorder = recorder
            activePlayer = player
            recordingStartedAt = Date()
            isRecording = true
            Log.capture.info("Audio recording started: \(recorder.outputURL.path, privacy: .public)")
        } catch {
            lastError = error.localizedDescription
            throw error
        }
    }

    /// Stops whatever recording is active and returns the produced file URL.
    public func stopRecording() async throws -> URL? {
        if let screenRecorder {
            isScreenRecording = false
            self.screenRecorder = nil
            defer {
                isRecording = false
                recordingStartedAt = nil
            }
            do {
                let url = try await screenRecorder.stop()
                lastOutputURL = url
                Log.capture.info("Screen recording saved: \(url.path, privacy: .private)")
                return url
            } catch {
                lastError = error.localizedDescription
                throw error
            }
        }
        if let segmentRecorder {
            self.segmentRecorder = nil
            defer {
                isRecording = false
                recordingStartedAt = nil
            }
            do {
                let endTime = lastKnownPlayerTime()
                let url = try await segmentRecorder.finish(at: endTime)
                lastOutputURL = url
                Log.capture.info("Recording saved: \(url.path, privacy: .private)")
                return url
            } catch {
                lastError = error.localizedDescription
                throw error
            }
        }
        if let realtimeRecorder {
            self.realtimeRecorder = nil
            defer {
                isRecording = false
                recordingStartedAt = nil
            }
            do {
                let url = try await realtimeRecorder.stop()
                lastOutputURL = url
                Log.capture.info("Realtime recording saved: \(url.path, privacy: .private)")
                return url
            } catch {
                lastError = error.localizedDescription
                throw error
            }
        }
        if !isRecording { return nil }
        throw CaptureError.notRecording
    }

    /// Timestamp used to trim the recorded segment. AppState may set an explicit
    /// hint; otherwise the active player's current position is used.
    private var stopTimeHint: CMTime = .positiveInfinity
    private weak var activePlayer: AVPlayer?

    /// Optional hint so the segment recorder knows where the user stopped.
    public func setStopTimeHint(_ time: CMTime) {
        stopTimeHint = time
    }

    private func lastKnownPlayerTime() -> CMTime {
        if stopTimeHint.isNumeric && !stopTimeHint.isPositiveInfinity {
            let hint = stopTimeHint
            stopTimeHint = .positiveInfinity
            return hint
        }
        if let activePlayer {
            return activePlayer.currentTime()
        }
        return .positiveInfinity
    }

    private static func isLiveStream(_ item: AVPlayerItem) -> Bool {
        !item.asset.duration.isNumeric
    }

    // MARK: Screen capture (ScreenCaptureKit)

    /// Captures a still screenshot of a display (SCScreenshotManager, macOS 14).
    public func screenSnapshot(settings: CaptureSettings,
                               displayID: CGDirectDisplayID? = nil) async throws -> URL {
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
            throw CaptureError.screenCaptureDenied
        }
        let content = try await SCShareableContent.current
        guard let display = Self.display(in: content, matching: displayID) else {
            throw CaptureError.screenCaptureUnavailable("no display available for capture")
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let configuration = SCStreamConfiguration()
        configuration.width = max(2, Int(CGDisplayPixelsWide(display.displayID)) & ~1)
        configuration.height = max(2, Int(CGDisplayPixelsHigh(display.displayID)) & ~1)
        configuration.showsCursor = true
        configuration.captureResolution = .best
        let image = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CGImage, Error>) in
            SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration) { image, error in
                if let image {
                    continuation.resume(returning: image)
                } else {
                    continuation.resume(throwing: CaptureError.screenCaptureUnavailable(error?.localizedDescription ?? "unknown error"))
                }
            }
        }
        let url = try CaptureOutput.writePNGorJPEG(image: image, settings: settings)
        lastSnapshotURL = url
        lastOutputURL = url
        Log.capture.info("Screen snapshot saved: \(url.path, privacy: .private)")
        return url
    }

    /// Synchronous start for the AppState/hotkey path. ScreenCaptureKit setup is
    /// async internally; failures are reported through lastError and isRecording
    /// stays false.
    public func startScreenRecording(settings: CaptureSettings,
                                     displayID: CGDirectDisplayID? = nil,
                                     includeMicrophone: Bool = false) throws {
        guard !isRecording else { throw CaptureError.recordingInProgress }
        lastError = nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.beginScreenRecording(settings: settings,
                                                    displayID: displayID,
                                                    includeMicrophone: includeMicrophone)
            } catch {
                self.lastError = error.localizedDescription
                self.isRecording = false
                self.isScreenRecording = false
                Log.capture.error("Screen recording failed to start: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Async start for callers that want deterministic error handling (tests/UI).
    public func startScreenRecording(settings: CaptureSettings,
                                     displayID: CGDirectDisplayID? = nil,
                                     includeMicrophone: Bool = false) async throws {
        guard !isRecording else { throw CaptureError.recordingInProgress }
        lastError = nil
        try await beginScreenRecording(settings: settings,
                                       displayID: displayID,
                                       includeMicrophone: includeMicrophone)
    }

    private func beginScreenRecording(settings: CaptureSettings,
                                      displayID: CGDirectDisplayID?,
                                      includeMicrophone: Bool) async throws {
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
            throw CaptureError.screenCaptureDenied
        }
        let content = try await SCShareableContent.current
        guard let display = Self.display(in: content, matching: displayID) else {
            throw CaptureError.screenCaptureUnavailable("no display available for capture")
        }
        let recorder = try ScreenRecorder(settings: settings, display: display, includeMicrophone: includeMicrophone)
        try await recorder.start()
        screenRecorder = recorder
        recordingStartedAt = Date()
        isRecording = true
        isScreenRecording = true
        Log.capture.info("Screen recording started: \(recorder.outputURL.path, privacy: .public)")
    }

    /// Stops only the screen recording (alias of stopRecording for clarity).
    public func stopScreenRecording() async throws -> URL? {
        guard isScreenRecording else { return nil }
        return try await stopRecording()
    }

    /// Available displays for the capture settings UI.
    public func availableDisplays() async throws -> [(id: CGDirectDisplayID, width: Int, height: Int)] {
        let content = try await SCShareableContent.current
        return content.displays.map {
            (id: $0.displayID, width: Int(CGDisplayPixelsWide($0.displayID)), height: Int(CGDisplayPixelsHigh($0.displayID)))
        }
    }

    private static func display(in content: SCShareableContent, matching id: CGDirectDisplayID?) -> SCDisplay? {
        if let id, let match = content.displays.first(where: { $0.displayID == id }) { return match }
        return content.displays.first
    }

    // MARK: Diagnostics

    /// True when a snapshot/record path is currently available for the asset.
    public func canCaptureVideo(from player: AVPlayer) -> Bool {
        guard let item = player.currentItem else { return false }
        return !item.asset.tracks(withMediaType: .video).isEmpty
    }

    public func cancelRecording() {
        segmentRecorder?.cancel()
        let realtime = realtimeRecorder, screen = screenRecorder
        if realtime != nil || screen != nil {
            Task {
                if let realtime { _ = try? await realtime.stop(); try? FileManager.default.removeItem(at: realtime.outputURL) }
                if let screen { _ = try? await screen.stop(); try? FileManager.default.removeItem(at: screen.outputURL) }
            }
        }
        stopTimeHint = .positiveInfinity; activePlayer = nil
        segmentRecorder = nil
        realtimeRecorder = nil
        screenRecorder = nil
        isRecording = false
        isScreenRecording = false
        recordingStartedAt = nil
    }
}