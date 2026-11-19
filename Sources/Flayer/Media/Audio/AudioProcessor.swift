//
//  AudioProcessor.swift
//  Flayer
//
//  Port of the classic audio processing features: 10/20-band equalizer,
//  balance, normalization, replay-gain approximation, audio delay and channel
//  layout reporting/downmix. Built on MTAudioProcessingTap (MediaToolbox)
//  attached through AVAudioMix on each audio track.
//
//  Why MTAudioProcessingTap
//  ------------------------
//  AVAudioMix alone cannot filter samples: it only carries volume ramps and an
//  optional tap. The tap is the only public API that lets the app process the
//  decoded PCM of an AVPlayerItem in real time, so the equalizer / normalizer /
//  delay / balance DSP lives there:
//  * AVMutableAudioMixInputParameters(track:) + audioTapProcessor applies the
//    same tap instance to every audio track of the current item.
//  * The tap is created with the postEffects flag, i.e. after AVFoundation's
//    own processing (varispeed, etc.), so the EQ sees final-rate audio.
//  * The tap's prepare callback receives a const AudioStreamBasicDescription:
//    on macOS 14 the tap cannot force a different channel count, so channel
//    layout conversion is performed by AVFoundation / the output device. The
//    processor reports the source layout, detects multichannel content and
//    performs an in-place ITU fold-down when the tap format is multichannel and
//    downmix/mono is requested (see REPORT.md for the platform limitation).
//
//  Real-time constraints: all buffers, filter state and scratch arrays are
//  allocated in prepare; the process callback performs no allocation, no
//  Objective-C messaging and takes only a short os_unfair_lock to snapshot the
//  settings generation. Settings hot-updates are picked up on the next audio
//  buffer without tearing down the tap.
//

import Foundation
import AVFoundation
import MediaToolbox
import AudioToolbox
import CoreMedia
import os
import Combine

// MARK: - Biquad

/// Direct Form II transposed biquad used by the equalizer bands.
private struct Biquad {
    var b0: Float = 1
    var b1: Float = 0
    var b2: Float = 0
    var a1: Float = 0
    var a2: Float = 0
    var z1: Float = 0
    var z2: Float = 0

    mutating func reset() {
        z1 = 0
        z2 = 0
    }

    @inline(__always)
    mutating func process(_ input: Float) -> Float {
        let output = b0 * input + z1
        z1 = b1 * input - a1 * output + z2
        z2 = b2 * input - a2 * output
        return output
    }

    /// RBJ audio-EQ-cookbook peaking filter.
    static func peaking(frequency: Double, q: Double, gainDB: Float, sampleRate: Double) -> Biquad {
        guard gainDB.isFinite, sampleRate > 0 else { return Biquad() }
        let f = min(max(frequency, 10), sampleRate * 0.49)
        let a = pow(10.0, Double(gainDB) / 40.0)
        let w0 = 2.0 * Double.pi * f / sampleRate
        let cosW = cos(w0)
        let alpha = sin(w0) / (2.0 * max(q, 0.05))
        let a0 = 1.0 + alpha / a
        let b0 = (1.0 + alpha * a) / a0
        let b1 = (-2.0 * cosW) / a0
        let b2 = (1.0 - alpha * a) / a0
        let a1 = (-2.0 * cosW) / a0
        let a2 = (1.0 - alpha / a) / a0
        return Biquad(b0: Float(b0), b1: Float(b1), b2: Float(b2),
                      a1: Float(a1), a2: Float(a2), z1: 0, z2: 0)
    }
}

// MARK: - Tap settings snapshot

/// Thread-safe settings snapshot shared by all taps of the current item. The
/// audio thread calls snapshot() once per process callback (short unfair lock),
/// the main actor updates it from AudioProcessor.update(settings:).
private final class AudioTapParameters: @unchecked Sendable {
    private var lock = os_unfair_lock_s()
    private var snapshotValue = AudioTapSnapshot()
    private var replayGainDB: Float = 0
    private var balanceValue: Float = 0
    private var generationValue: UInt64 = 1
    private var processCallbackCount: UInt64 = 0

    func update(settings: AudioSettings, replayGainDB: Float, balance: Float) {
        os_unfair_lock_lock(&lock)
        snapshotValue = AudioTapSnapshot(settings: settings)
        self.replayGainDB = replayGainDB
        self.balanceValue = balance
        generationValue &+= 1
        os_unfair_lock_unlock(&lock)
    }

    func setReplayGain(_ dB: Float) {
        os_unfair_lock_lock(&lock)
        replayGainDB = dB
        generationValue &+= 1
        os_unfair_lock_unlock(&lock)
    }

    func snapshot() -> AudioTapSnapshot {
        os_unfair_lock_lock(&lock)
        var value = snapshotValue
        value.replayGainDB = replayGainDB
        value.balance = balanceValue
        value.generation = generationValue
        os_unfair_lock_unlock(&lock)
        return value
    }

    func noteProcessCallback() {
        os_unfair_lock_lock(&lock)
        processCallbackCount &+= 1
        os_unfair_lock_unlock(&lock)
    }

    func diagnostics() -> (callbacks: UInt64, generation: UInt64) {
        os_unfair_lock_lock(&lock)
        let value = (processCallbackCount, generationValue)
        os_unfair_lock_unlock(&lock)
        return value
    }
}

private struct AudioTapSnapshot {
    var settings = AudioSettings()
    var replayGainDB: Float = 0
    var balance: Float = 0
    var generation: UInt64 = 1

    init() {}

    init(settings: AudioSettings) {
        self.settings = settings
    }

    var isNeutral: Bool {
        if settings.equalizerEnabled { return false }
        if settings.normalize { return false }
        if settings.replayGain && abs(replayGainDB) > 0.01 { return false }
        if settings.audioDelayMs != 0 { return false }
        if abs(balance) > 0.001 { return false }
        if settings.downmix { return false }
        if settings.channels == "mono" { return false }
        return true
    }
}

// MARK: - Tap context

/// Per-track DSP state. Only touched by the audio thread (prepare/unprepare/
/// process) after construction, so no locking is needed for the state itself.
private final class AudioTapContext: @unchecked Sendable {
    let parameters: AudioTapParameters
    var format = AudioStreamBasicDescription()
    var sampleKind: SampleKind = .unknown
    var channelCount: Int = 2
    var sampleRate: Double = 44100
    var interleaved: Bool = true

    var filters: [[Biquad]] = []
    var bandCount: Int = 0
    var preparedGeneration: UInt64 = 0

    var delayRing: [Float] = []
    var delayWriteIndex: Int = 0
    var delayFrames: Int = 0
    var maxDelayFrames: Int = 0
    var negativeSkipRemaining: Int = 0

    var normalizeEnvelope: Float = 0
    var normalizeGain: Float = 1

    var scratchSamples: [Float] = []
    var scratchPointers: [UnsafeMutableRawPointer?] = []
    var isPrepared = false

    enum SampleKind {
        case float32
        case int16
        case int32
        case unknown
    }

    init(parameters: AudioTapParameters) {
        self.parameters = parameters
    }

    func prepare(maxFrames: Int, format asbd: AudioStreamBasicDescription) {
        format = asbd
        sampleRate = asbd.mSampleRate > 0 ? asbd.mSampleRate : 44100
        channelCount = max(1, min(Int(asbd.mChannelsPerFrame), 16))
        interleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) == 0
        if asbd.mFormatID == kAudioFormatLinearPCM {
            let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
            let isSigned = (asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0
            if isFloat && asbd.mBitsPerChannel == 32 {
                sampleKind = .float32
            } else if isSigned && asbd.mBitsPerChannel == 16 {
                sampleKind = .int16
            } else if isSigned && asbd.mBitsPerChannel == 32 {
                sampleKind = .int32
            } else {
                sampleKind = .unknown
            }
        } else {
            sampleKind = .unknown
        }

        let snapshot = parameters.snapshot()
        bandCount = max(10, snapshot.settings.equalizerBands.count)
        filters = Array(repeating: Array(repeating: Biquad(), count: bandCount),
                        count: channelCount)
        maxDelayFrames = Int(min(max(sampleRate * 3.0, 512), 480_000))
        delayRing = [Float](repeating: 0, count: maxDelayFrames * channelCount)
        delayWriteIndex = 0
        negativeSkipRemaining = 0
        normalizeEnvelope = 0
        normalizeGain = 1
        scratchSamples = [Float](repeating: 0, count: channelCount)
        scratchPointers = [UnsafeMutableRawPointer?](repeating: nil, count: channelCount)
        preparedGeneration = 0
        isPrepared = true
        _ = maxFrames
    }

    func unprepare() {
        isPrepared = false
        filters = []
        delayRing = []
        scratchSamples = []
        scratchPointers = []
    }

    /// Recomputes EQ coefficients / delay offsets when settings change.
    func reconfigure(_ snapshot: AudioTapSnapshot) {
        let settings = snapshot.settings
        let frequencies = AudioProcessor.bandFrequencies(count: bandCount)
        let gains = settings.equalizerBands
        for channel in 0..<channelCount {
            for band in 0..<bandCount {
                let gain: Float = (settings.equalizerEnabled && band < gains.count)
                    ? max(-24, min(24, gains[band])) : 0
                filters[channel][band] = Biquad.peaking(
                    frequency: frequencies[band],
                    q: 1.41,
                    gainDB: gain,
                    sampleRate: sampleRate)
            }
        }
        let requestedFrames = Int((Double(settings.audioDelayMs) / 1000.0) * sampleRate)
        let clamped = max(-maxDelayFrames + 1, min(maxDelayFrames - 1, requestedFrames))
        delayFrames = clamped
        if clamped < 0 {
            negativeSkipRemaining = -clamped
            delayWriteIndex = 0
        } else {
            negativeSkipRemaining = 0
            delayWriteIndex = 0
        }
        normalizeEnvelope = 0
        normalizeGain = 1
        preparedGeneration = snapshot.generation
    }
}

// MARK: - C callbacks

private func audioTapInit(_ tap: MTAudioProcessingTap,
                          _ clientInfo: UnsafeMutableRawPointer?,
                          _ tapStorageOut: UnsafeMutablePointer<UnsafeMutableRawPointer?>) {
    tapStorageOut.pointee = clientInfo
}

private func audioTapFinalize(_ tap: MTAudioProcessingTap) {
    let storage = MTAudioProcessingTapGetStorage(tap)
    Unmanaged<AudioTapContext>.fromOpaque(storage).release()
}

private func audioTapPrepare(_ tap: MTAudioProcessingTap,
                             _ maxFrames: CMItemCount,
                             _ processingFormat: UnsafePointer<AudioStreamBasicDescription>) {
    let storage = MTAudioProcessingTapGetStorage(tap)
    let context = Unmanaged<AudioTapContext>.fromOpaque(storage).takeUnretainedValue()
    context.prepare(maxFrames: Int(maxFrames), format: processingFormat.pointee)
}

private func audioTapUnprepare(_ tap: MTAudioProcessingTap) {
    let storage = MTAudioProcessingTapGetStorage(tap)
    let context = Unmanaged<AudioTapContext>.fromOpaque(storage).takeUnretainedValue()
    context.unprepare()
}

private func audioTapProcess(_ tap: MTAudioProcessingTap,
                             _ numberFrames: CMItemCount,
                             _ flags: MTAudioProcessingTapFlags,
                             _ bufferListInOut: UnsafeMutablePointer<AudioBufferList>,
                             _ numberFramesOut: UnsafeMutablePointer<CMItemCount>,
                             _ flagsOut: UnsafeMutablePointer<MTAudioProcessingTapFlags>) {
    var sourceFlags = flags
    var timeRange = CMTimeRange.zero
    var sourceFramesOut: CMItemCount = 0
    let status = MTAudioProcessingTapGetSourceAudio(tap, numberFrames, bufferListInOut,
                                                    &sourceFlags, &timeRange, &sourceFramesOut)
    guard status == noErr else {
        numberFramesOut.pointee = 0
        flagsOut.pointee = sourceFlags
        return
    }
    numberFramesOut.pointee = sourceFramesOut
    flagsOut.pointee = sourceFlags
    let frames = Int(sourceFramesOut)
    guard frames > 0 else { return }

    let storage = MTAudioProcessingTapGetStorage(tap)
    let context = Unmanaged<AudioTapContext>.fromOpaque(storage).takeUnretainedValue()
    context.process(bufferList: bufferListInOut, frames: frames)
}

// MARK: - AudioTapContext processing

private extension AudioTapContext {
    func process(bufferList: UnsafeMutablePointer<AudioBufferList>, frames: Int) {
        guard isPrepared, sampleKind != .unknown, channelCount > 0 else { return }
        parameters.noteProcessCallback()
        let snapshot = parameters.snapshot()
        if snapshot.generation != preparedGeneration {
            reconfigure(snapshot)
        }
        guard !snapshot.isNeutral || snapshot.settings.downmix else {
            if snapshot.settings.downmix { applyDownmixIfNeeded(bufferList: bufferList, frames: frames, snapshot: snapshot) }
            return
        }

        let abl = UnsafeMutableAudioBufferListPointer(bufferList)
        let bufferCount = abl.count
        let interleavedLayout: Bool
        var stride = 1
        if bufferCount == 1 {
            interleavedLayout = true
            stride = max(1, Int(abl[0].mNumberChannels))
            scratchPointers[0] = abl[0].mData
        } else {
            interleavedLayout = false
            stride = 1
            for index in 0..<min(bufferCount, channelCount) {
                scratchPointers[index] = abl[index].mData
            }
        }

        let settings = snapshot.settings
        let balance = max(-1, min(1, snapshot.balance))
        let leftGain: Float = balance <= 0 ? 1 : 1 - balance
        let rightGain: Float = balance >= 0 ? 1 : 1 + balance
        let replayGainLinear: Float = pow(10, snapshot.replayGainDB / 20)
        let mono = settings.channels == "mono"
        let normalize = settings.normalize
        let eqEnabled = settings.equalizerEnabled

        var normalizeEnvelope = self.normalizeEnvelope
        var normalizeGain = self.normalizeGain

        for frame in 0..<frames {
            // 1. Read one frame of samples (deinterleaved scratch).
            for channel in 0..<channelCount {
                let pointer = scratchPointers[channel]
                let index = interleavedLayout ? frame * stride + channel : frame
                scratchSamples[channel] = readSample(pointer: pointer, index: index)
            }

            // 2. Stereo to dual mono if requested.
            if mono && channelCount >= 2 {
                let mixed = (scratchSamples[0] + scratchSamples[1]) * 0.5
                scratchSamples[0] = mixed
                scratchSamples[1] = mixed
            }

            // 3. Equalizer cascade.
            if eqEnabled {
                for channel in 0..<channelCount {
                    var sample = scratchSamples[channel]
                    for band in 0..<bandCount {
                        sample = filters[channel][band].process(sample)
                    }
                    scratchSamples[channel] = sample
                }
            }

            // 4. Balance (first two channels are left/right).
            if abs(balance) > 0.0001 {
                scratchSamples[0] *= leftGain
                if channelCount > 1 { scratchSamples[1] *= rightGain }
            }

            // 5. Normalization: simple peak-follower with 20 dB max boost and a
            //    -1 dBFS target. Documented approximation of the classic
            //    RMS-window normalizer (see REPORT.md).
            if normalize {
                var peak: Float = 0
                for channel in 0..<channelCount {
                    peak = max(peak, abs(scratchSamples[channel]))
                }
                let release: Float = 0.99997
                normalizeEnvelope = max(peak, normalizeEnvelope * release)
                let target: Float = 0.891
                let desired: Float = normalizeEnvelope > 0.0001
                    ? min(10, target / normalizeEnvelope) : 1
                let attack: Float = 0.0005
                normalizeGain += (desired - normalizeGain) * attack
                for channel in 0..<channelCount {
                    scratchSamples[channel] *= normalizeGain
                }
            }

            // 6. Replay gain approximation.
            if abs(snapshot.replayGainDB) > 0.01 {
                for channel in 0..<channelCount {
                    scratchSamples[channel] *= replayGainLinear
                }
            }

            // 7. Audio delay through the per-channel ring buffer.
            if delayFrames != 0 {
                if delayFrames > 0 {
                    let capacity = maxDelayFrames
                    for channel in 0..<channelCount {
                        delayRing[delayWriteIndex * channelCount + channel] = scratchSamples[channel]
                    }
                    var readIndex = delayWriteIndex - delayFrames
                    if readIndex < 0 { readIndex += capacity }
                    for channel in 0..<channelCount {
                        scratchSamples[channel] = delayRing[readIndex * channelCount + channel]
                    }
                    delayWriteIndex += 1
                    if delayWriteIndex >= capacity { delayWriteIndex = 0 }
                } else if negativeSkipRemaining > 0 {
                    negativeSkipRemaining -= 1
                    for channel in 0..<channelCount {
                        scratchSamples[channel] = 0
                    }
                }
            }

            // 8. Write back.
            for channel in 0..<channelCount {
                let pointer = scratchPointers[channel]
                let index = interleavedLayout ? frame * stride + channel : frame
                writeSample(scratchSamples[channel], pointer: pointer, index: index)
            }
        }

        self.normalizeEnvelope = normalizeEnvelope
        self.normalizeGain = normalizeGain

        if settings.downmix {
            applyDownmixIfNeeded(bufferList: bufferList, frames: frames, snapshot: snapshot)
        }
    }

    func applyDownmixIfNeeded(bufferList: UnsafeMutablePointer<AudioBufferList>,
                              frames: Int,
                              snapshot: AudioTapSnapshot) {
        guard channelCount > 2, sampleKind == .float32 || sampleKind == .int16 || sampleKind == .int32 else { return }
        let abl = UnsafeMutableAudioBufferListPointer(bufferList)
        guard abl.count == 1, let data = abl[0].mData else { return }
        let stride = max(1, Int(abl[0].mNumberChannels))
        guard stride >= 6 else { return }
        // ITU-R BS.775 style fold-down of a 5.1/7.1 layout into the first two
        // channels; remaining channels are muted. The output device usually
        // performs its own downmix before the tap, so this path only triggers on
        // multichannel output configurations.
        for frame in 0..<frames {
            let base = frame * stride
            let left = readSample(pointer: data, index: base)
            let right = readSample(pointer: data, index: base + 1)
            let center = readSample(pointer: data, index: base + 2)
            let lfe = stride > 3 ? readSample(pointer: data, index: base + 3) : 0
            let surroundLeft = stride > 4 ? readSample(pointer: data, index: base + 4) : 0
            let surroundRight = stride > 5 ? readSample(pointer: data, index: base + 5) : 0
            let mixedLeft = left + 0.707 * center + 0.707 * surroundLeft + 0.5 * lfe
            let mixedRight = right + 0.707 * center + 0.707 * surroundRight + 0.5 * lfe
            writeSample(mixedLeft, pointer: data, index: base)
            writeSample(mixedRight, pointer: data, index: base + 1)
            for channel in 2..<stride {
                writeSample(0, pointer: data, index: base + channel)
            }
        }
        _ = snapshot
    }

    @inline(__always)
    func readSample(pointer: UnsafeMutableRawPointer?, index: Int) -> Float {
        guard let pointer, index >= 0 else { return 0 }
        switch sampleKind {
        case .float32:
            return pointer.assumingMemoryBound(to: Float.self)[index]
        case .int16:
            return Float(pointer.assumingMemoryBound(to: Int16.self)[index]) / 32768.0
        case .int32:
            return Float(pointer.assumingMemoryBound(to: Int32.self)[index]) / 2147483648.0
        case .unknown:
            return 0
        }
    }

    @inline(__always)
    func writeSample(_ value: Float, pointer: UnsafeMutableRawPointer?, index: Int) {
        guard let pointer, index >= 0 else { return }
        switch sampleKind {
        case .float32:
            pointer.assumingMemoryBound(to: Float.self)[index] = value
        case .int16:
            let clamped = max(-1, min(1, value))
            pointer.assumingMemoryBound(to: Int16.self)[index] = Int16(clamped * 32767.0)
        case .int32:
            let clamped = max(-1, min(1, value))
            pointer.assumingMemoryBound(to: Int32.self)[index] = Int32(clamped * 2147483647.0)
        case .unknown:
            break
        }
    }
}

// MARK: - Public models

public enum AudioPassthroughStatus: Equatable {
    case unknown
    case disabled
    case available(codec: String, channels: Int)
    case unavailable(reason: String)

    public var description: String {
        switch self {
        case .unknown: return "Unknown"
        case .disabled: return "Disabled"
        case let .available(codec, channels): return "Available (\(codec), \(channels) ch)"
        case let .unavailable(reason): return "Unavailable (\(reason))"
        }
    }
}

public struct EqualizerPreset: Identifiable, Hashable {
    public let name: String
    public let gains: [Float]
    public var id: String { name }

    public init(name: String, gains: [Float]) {
        self.name = name
        self.gains = gains
    }
}

// MARK: - AudioProcessor

/// Audio post-processing chain: 10-band (or arbitrary) graphic EQ, balance,
/// normalization, replay-gain approximation, audio delay and channel layout
/// handling through MTAudioProcessingTap / AVAudioMix.
@MainActor
public final class AudioProcessor: ObservableObject {
    // MARK: Published state

    @Published public var settings: AudioSettings {
        didSet { pushParameters() }
    }

    /// Stereo balance, -1 = full left, 0 = centre, +1 = full right. Not part of
    /// AudioSettings today, so it lives on the processor (recommended AppState
    /// wiring: audio.balance = ...).
    @Published public var balance: Float = 0 {
        didSet { pushParameters() }
    }

    @Published public private(set) var isAttached: Bool = false
    @Published public private(set) var isTapActive: Bool = false
    @Published public private(set) var passthroughStatus: AudioPassthroughStatus = .unknown
    @Published public private(set) var sourceChannelLayout: String = "unknown"
    @Published public private(set) var replayGainDB: Float = 0
    @Published public private(set) var lastError: String?

    /// Eventual fallbacks when Metal/AVFoundation are restricted.
    public let supportsTap: Bool

    private let parameters = AudioTapParameters()
    private var player: AVPlayer?
    private var currentItemObservation: NSKeyValueObservation?
    private var replayGainTask: Task<Void, Never>?
    private var currentItem: AVPlayerItem?

    // MARK: Init

    public init() {
        self.settings = AudioSettings()
        self.supportsTap = true
    }

    public init(settings: AudioSettings) {
        self.settings = settings
        self.supportsTap = true
        pushParameters()
    }

    // MARK: Public API (Lead contract)

    /// Attaches to an AVPlayer: applies the audio mix to the current item and
    /// re-applies automatically whenever the player's item changes.
    public func attach(to player: AVPlayer) {
        if self.player === player { return }
        detach()
        self.player = player
        isAttached = true
        currentItem = player.currentItem
        currentItemObservation = player.observe(\.currentItem, options: [.new]) { [weak self] player, _ in
            Task { @MainActor in
                guard let self else { return }
                self.currentItem = player.currentItem
                self.apply(to: player.currentItem, settings: self.settings)
                self.scheduleReplayGainProbe()
            }
        }
        apply(to: player.currentItem, settings: settings)
        scheduleReplayGainProbe()
    }

    public func detach() {
        currentItemObservation?.invalidate()
        currentItemObservation = nil
        if let player, let item = player.currentItem { item.audioMix = nil }
        if let currentItem { currentItem.audioMix = nil }
        currentItem = nil
        player = nil
        isAttached = false
        isTapActive = false
        replayGainTask?.cancel()
        replayGainTask = nil
    }

    /// Convenience alias so both detach() and detach(from:) call styles compile.
    public func detach(from player: AVPlayer) {
        if self.player === player { detach() }
    }

    /// Applies new settings and updates the running DSP without rebuilding the
    /// tap (unless the band count changed, which needs a fresh tap).
    public func update(settings: AudioSettings) {
        var newSettings = settings
        newSettings.muted = settings.muted
        let bandCountChanged = newSettings.equalizerBands.count != self.settings.equalizerBands.count
        self.settings = newSettings
        pushParameters()
        if bandCountChanged, let player {
            apply(to: player.currentItem, settings: newSettings)
        }
    }

    /// Installs (or clears) the audio mix on an AVPlayerItem. Nil-safe.
    public func apply(to item: AVPlayerItem?, settings: AudioSettings) {
        self.settings = settings
        pushParameters()
        guard let item else { return }
        let asset = item.asset
        let mix = makeAudioMix(for: asset, settings: settings)
        item.audioMix = mix
        isTapActive = (mix != nil)
        scheduleReplayGainProbe()
    }

    /// Builds an AVAudioMix with a post-effects MTAudioProcessingTap for every
    /// audio track. Returns nil when no audio processing is requested (or when
    /// passthrough is active), which keeps playback on the untouched path.
    public func makeAudioMix(for asset: AVAsset, settings: AudioSettings) -> AVAudioMix? {
        guard !settings.passthrough else {
            passthroughStatus = .disabled
            isTapActive = false
            return nil
        }
        let tracks = asset.tracks(withMediaType: .audio)
        guard !tracks.isEmpty else { return nil }

        let status = Self.detectPassthrough(in: tracks)
        passthroughStatus = status
        if case .available = status {
            // Compressed bitstream: leave it to AVFoundation / the output device.
            isTapActive = false
            return nil
        }

        let snapshot = AudioTapSnapshot(settings: settings)
        let needsProcessing = !snapshot.isNeutral || settings.equalizerEnabled
        guard needsProcessing else {
            sourceChannelLayout = Self.describeLayout(tracks: tracks)
            return nil
        }
        sourceChannelLayout = Self.describeLayout(tracks: tracks)

        let mix = AVMutableAudioMix()
        var inputs: [AVMutableAudioMixInputParameters] = []
        for track in tracks {
            guard let tap = makeTap() else { continue }
            let input = AVMutableAudioMixInputParameters(track: track)
            input.trackID = track.trackID
            input.audioTapProcessor = tap
            inputs.append(input)
        }
        guard !inputs.isEmpty else { return nil }
        mix.inputParameters = inputs
        return mix
    }

    /// Best-effort ReplayGain lookup (ID3/iTunes/QuickTime tags). The returned
    /// gain is a track-level approximation: classic also supports album gain
    /// and peak-based clipping protection, which need a full tag parser.
    public func prepareReplayGain(for asset: AVAsset) async -> Float? {
        guard settings.replayGain else { return nil }
        var gainDB: Float?
        let formats = (try? await asset.load(.availableMetadataFormats)) ?? []
        for format in formats {
            let items = (try? await asset.loadMetadata(for: format)) ?? []
            for item in items {
                guard let value = item.stringValue else { continue }
                let identifier = item.identifier?.rawValue.lowercased() ?? ""
                let key = (item.key as? String)?.lowercased() ?? ""
                let extraText = item.extraAttributes?.values.compactMap { $0 as? String }.joined(separator: " ").lowercased() ?? ""
                let haystack = identifier + " " + key + " " + extraText
                guard haystack.contains("replaygain") else { continue }
                if haystack.contains("track_gain") || haystack.contains("track gain") {
                    gainDB = Self.parseReplayGainDB(value)
                    if gainDB != nil { break }
                }
            }
            if gainDB != nil { break }
        }
        if let gainDB {
            replayGainDB = gainDB
            parameters.setReplayGain(gainDB)
        }
        return gainDB
    }

    /// Diagnostics for the tap (number of process callbacks served, settings
    /// generation currently applied). Used by the tests/diagnostics window.
    public func tapDiagnostics() -> (processCallbacks: Int, settingsGeneration: Int) {
        let value = parameters.diagnostics()
        return (Int(value.callbacks), Int(value.generation))
    }

    public func setReplayGain(dB: Float) {
        replayGainDB = dB
        parameters.setReplayGain(dB)
    }

    // MARK: EQ metadata

    /// Standard 10-band centres (31 Hz .. 16 kHz) for exactly ten bands; for any
    /// other count a logarithmic 25 Hz .. 20 kHz grid is used (20-band presets).
    public nonisolated static func bandFrequencies(count: Int) -> [Double] {
        let n = max(1, count)
        if n == 10 {
            return [31, 62, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
        }
        let low = 25.0
        let high = 20000.0
        return (0..<n).map { index in
            low * pow(high / low, Double(index) / Double(n - 1))
        }
    }

    public nonisolated static let equalizerPresets: [EqualizerPreset] = [
        EqualizerPreset(name: "Flat", gains: Array(repeating: 0, count: 10)),
        EqualizerPreset(name: "Classical", gains: [0, 0, 0, 0, 0, 0, -2, -2, -2, -4]),
        EqualizerPreset(name: "Club", gains: [0, 0, 4, 3, 2, 0, 0, 0, 0, 0]),
        EqualizerPreset(name: "Dance", gains: [5, 4, 2, 0, 0, -1, -2, -3, -3, 0]),
        EqualizerPreset(name: "Full Bass", gains: [6, 6, 6, 5, 4, 2, 0, -1, -2, -3]),
        EqualizerPreset(name: "Full Bass & Treble", gains: [5, 4, 3, 1, 0, -1, 0, 2, 4, 5]),
        EqualizerPreset(name: "Full Treble", gains: [-4, -3, -2, 0, 1, 3, 5, 6, 6, 6]),
        EqualizerPreset(name: "Headphones", gains: [3, 3, 2, 1, 0, -1, 0, 2, 3, 3]),
        EqualizerPreset(name: "Live", gains: [-1, 0, 1, 2, 3, 3, 2, 1, 0, -1]),
        EqualizerPreset(name: "Pop", gains: [-1, 1, 3, 3, 2, 0, -1, -1, -1, -1]),
        EqualizerPreset(name: "Reggae", gains: [0, 0, 1, 0, 0, -1, -2, -2, 0, 0]),
        EqualizerPreset(name: "Rock", gains: [4, 3, 2, 0, -1, -1, 0, 2, 3, 4]),
        EqualizerPreset(name: "Soft Rock", gains: [2, 1, 0, -1, -1, 0, 1, 2, 2, 2]),
        EqualizerPreset(name: "Techno", gains: [4, 3, 1, 0, -1, -2, -1, 1, 3, 4]),
        EqualizerPreset(name: "Vocal", gains: [-1, 0, 1, 2, 3, 3, 2, 1, 0, -1]),
    ]

    public nonisolated static func preset(named name: String) -> EqualizerPreset? {
        equalizerPresets.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    // MARK: Helpers

    private func pushParameters() {
        parameters.update(settings: settings, replayGainDB: replayGainDB, balance: balance)
        if settings.passthrough {
            passthroughStatus = .disabled
        }
    }

    private func makeTap() -> MTAudioProcessingTap? {
        let context = AudioTapContext(parameters: parameters)
        let retained = Unmanaged.passRetained(context)
        var callbacks = MTAudioProcessingTapCallbacks(
            version: 0,
            clientInfo: retained.toOpaque(),
            init: audioTapInit,
            finalize: audioTapFinalize,
            prepare: audioTapPrepare,
            unprepare: audioTapUnprepare,
            process: audioTapProcess)
        // kMTAudioProcessingTapCreationFlag_PostEffects == (1 << 1)
        let flags: MTAudioProcessingTapCreationFlags = 1 << 1
        var tapOut: MTAudioProcessingTap?
        let status = MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, flags, &tapOut)
        guard status == noErr, let tapOut else {
            retained.release()
            lastError = "MTAudioProcessingTapCreate failed (OSStatus \(status))"
            Log.playback.error("AudioProcessor: tap creation failed, status \(status, privacy: .public)")
            return nil
        }
        return tapOut
    }

    /// ReplayGain probing needs the current asset; scheduled after item changes.
    private func scheduleReplayGainProbe() {
        replayGainTask?.cancel()
        guard settings.replayGain, let asset = (currentItem ?? player?.currentItem)?.asset else { return }
        replayGainTask = Task { [weak self] in
            guard let self else { return }
            let db = await self.prepareReplayGain(for: asset)
            if let db, self.settings.replayGain {
                Log.playback.info("ReplayGain: \(db, privacy: .public) dB")
            }
        }
    }

    nonisolated static func parseReplayGainDB(_ value: String) -> Float? {
        let upper = value.uppercased()
        guard let range = upper.range(of: "REPLAYGAIN_TRACK_GAIN") ?? upper.range(of: "TRACK_GAIN") ?? upper.range(of: "DB") else { return nil }
        var remainder = String(upper[range.upperBound...])
        remainder = remainder.replacingOccurrences(of: "=", with: " ")
        let scanner = Scanner(string: remainder)
        scanner.charactersToBeSkipped = CharacterSet(charactersIn: " \t")
        guard let number = scanner.scanDouble() else { return nil }
        return Float(number)
    }

    nonisolated static func detectPassthrough(in tracks: [AVAssetTrack]) -> AudioPassthroughStatus {
        let compressed: Set<String> = ["ac-3", "ec-3", "dtsc", "dtsh", "dtsl", "mlpa", "trhd"]
        for track in tracks {
            guard let rawFormat = track.formatDescriptions.first else { continue }
            let format = rawFormat as! CMFormatDescription
            let subType = CMFormatDescriptionGetMediaSubType(format)
            let codec = fourCC(subType)
            let channels = channelCount(of: format)
            if compressed.contains(codec.lowercased()) {
                return .available(codec: codec, channels: channels)
            }
        }
        return .unavailable(reason: "source audio is not a compressed bitstream")
    }

    nonisolated static func describeLayout(tracks: [AVAssetTrack]) -> String {
        guard let rawFormat = tracks.first?.formatDescriptions.first else { return "unknown" }
        let format = rawFormat as! CMFormatDescription
        return describeLayout(channels: channelCount(of: format))
    }

    nonisolated static func describeLayout(channels: Int) -> String {
        switch channels {
        case 1: return "mono"
        case 2: return "stereo"
        case 3: return "2.1"
        case 4: return "quadraphonic"
        case 6: return "5.1"
        case 7: return "6.1"
        case 8: return "7.1"
        default: return "\(channels) channel"
        }
    }

    nonisolated static func channelCount(of format: CMFormatDescription) -> Int {
        guard let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee else { return 0 }
        return Int(asbd.mChannelsPerFrame)
    }

    nonisolated static func fourCC(_ code: FourCharCode) -> String {
        let bytes: [UInt8] = [
            UInt8((code >> 24) & 0xFF), UInt8((code >> 16) & 0xFF),
            UInt8((code >> 8) & 0xFF), UInt8(code & 0xFF),
        ]
        return String(bytes: bytes, encoding: .ascii) ?? "????"
    }
}
