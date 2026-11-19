import Foundation
import AVFoundation
import Accelerate
import Combine

/// Audio spectrum analyzer backing the "Enable visualization for audio tracks"
/// option. It decodes the media's audio
/// track offline into a compact 32-band spectrogram and replays it in sync with
/// the player clock — the equivalent of the classic spectrum visualizer without
/// needing a system audio tap.
@MainActor
public final class AudioVisualizerAnalyzer: ObservableObject {
    public static let bandCount = 32
    public static let frameInterval: Double = 0.1

    @Published public private(set) var bands: [Float] = Array(repeating: 0, count: bandCount)
    @Published public private(set) var peaks: [Float] = Array(repeating: 0, count: bandCount)
    @Published public private(set) var isAnalyzing = false
    @Published public private(set) var hasSpectrum = false
    @Published public private(set) var analyzedDuration: Double = 0
    @Published public var isEnabled: Bool = true

    private var spectrogram: [[Float]] = []
    private var generation = 0
    private var smoothed: [Float] = Array(repeating: 0, count: 32)

    public init() {}

    public func reset() {
        generation += 1
        spectrogram = []
        bands = Array(repeating: 0, count: Self.bandCount)
        peaks = bands
        smoothed = bands
        hasSpectrum = false
        analyzedDuration = 0
        isAnalyzing = false
    }

    /// Decodes the audio track of the given file into a 32-band spectrogram.
    public func analyze(url: URL) async {
        generation += 1
        let current = generation
        isAnalyzing = true
        hasSpectrum = false
        spectrogram = []
        analyzedDuration = 0
        bands = Array(repeating: 0, count: Self.bandCount)
        peaks = bands
        let result = await Task.detached(priority: .utility) {
            let asset = AVURLAsset(url: url)
            return await Self.analyzeAsset(asset)
        }.value
        guard current == generation else { return }
        isAnalyzing = false
        spectrogram = result
        analyzedDuration = Double(result.count) * Self.frameInterval
        hasSpectrum = !result.isEmpty
    }

    /// Advances the published bands to the given playback time.
    public func update(time: Double) {
        guard !spectrogram.isEmpty else { return }
        let index = Int(max(0, time) / Self.frameInterval)
        guard index >= 0, index < spectrogram.count else {
            bands = Array(repeating: 0, count: Self.bandCount)
            return
        }
        let frame = spectrogram[index]
        var output = [Float](repeating: 0, count: Self.bandCount)
        for band in 0..<Self.bandCount where band < frame.count {
            let target = frame[band]
            let previous = smoothed[band]
            let smoothedValue = target > previous ? target : previous * 0.82 + target * 0.18
            output[band] = smoothedValue
            smoothed[band] = smoothedValue
            peaks[band] = max(peaks[band] * 0.96, smoothedValue)
        }
        bands = output
    }

    // MARK: - Offline analysis

    private nonisolated static func analyzeAsset(_ asset: AVAsset) async -> [[Float]] {
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first else { return [] }
        let sampleRate: Double = 44_100
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVNumberOfChannelsKey: 1,
            AVSampleRateKey: sampleRate
        ]
        guard let reader = try? AVAssetReader(asset: asset) else { return [] }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return [] }
        reader.add(output)
        guard reader.startReading() else { return [] }

        let fftSize = 1024
        let log2n = vDSP_Length(10)
        let hop = Int(sampleRate * Self.frameInterval)
        guard let fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return [] }
        defer { vDSP_destroy_fftsetup(fftSetup) }

        var window = [Float](repeating: 0, count: fftSize)
        vDSP_hann_window(&window, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))

        // Log-spaced band edges (20 Hz ... 16 kHz) mapped onto FFT bins.
        let bandCount = Self.bandCount
        let minFrequency = 20.0
        let maxFrequency = min(16_000.0, sampleRate / 2)
        var binEdges = [Int](repeating: 0, count: bandCount + 1)
        for band in 0...bandCount {
            let fraction = Double(band) / Double(bandCount)
            let frequency = minFrequency * pow(maxFrequency / minFrequency, fraction)
            let bin = Int((frequency / (sampleRate / 2)) * Double(fftSize / 2))
            binEdges[band] = min(max(1, bin), fftSize / 2 - 1)
        }

        var pending: [Float] = []
        pending.reserveCapacity(hop * 4)
        var frames: [[Float]] = []
        var frameBuffer = [Float](repeating: 0, count: fftSize)
        var real = [Float](repeating: 0, count: fftSize / 2)
        var imag = [Float](repeating: 0, count: fftSize / 2)
        var magnitudes = [Float](repeating: 0, count: fftSize / 2)

        func processPending() {
            while pending.count >= hop && pending.count >= fftSize {
                let windowSlice = Array(pending[0..<fftSize])
                pending.removeFirst(hop)
                frameBuffer = windowSlice
                vDSP_vmul(windowSlice, 1, window, 1, &frameBuffer, 1, vDSP_Length(fftSize))
                real.withUnsafeMutableBufferPointer { realPtr in
                    imag.withUnsafeMutableBufferPointer { imagPtr in
                        var split = DSPSplitComplex(realp: realPtr.baseAddress!,
                                                    imagp: imagPtr.baseAddress!)
                        frameBuffer.withUnsafeBufferPointer { buffer in
                            buffer.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: fftSize / 2) { complexPtr in
                                vDSP_ctoz(complexPtr, 2, &split, 1, vDSP_Length(fftSize / 2))
                            }
                        }
                        vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                        vDSP_zvabs(&split, 1, &magnitudes, 1, vDSP_Length(fftSize / 2))
                    }
                }
                var bands = [Float](repeating: 0, count: bandCount)
                for band in 0..<bandCount {
                    let lower = binEdges[band]
                    let upper = max(lower + 1, binEdges[band + 1])
                    let slice = magnitudes[lower..<min(upper, magnitudes.count)]
                    guard !slice.isEmpty else { continue }
                    let mean = slice.reduce(0, +) / Float(slice.count)
                    bands[band] = sqrtf(max(0, mean)) * 0.25
                }
                frames.append(bands)
                if frames.count >= 72_000 { break } // 2 hours at 10 fps
            }
        }

        while let sampleBuffer = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
            var length = 0
            var pointer: UnsafeMutablePointer<Int8>?
            let status = CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil,
                                                     totalLengthOut: &length, dataPointerOut: &pointer)
            guard status == kCMBlockBufferNoErr, let pointer else { continue }
            let floatCount = length / MemoryLayout<Float>.size
            pointer.withMemoryRebound(to: Float.self, capacity: floatCount) { floats in
                pending.append(contentsOf: UnsafeBufferPointer(start: floats, count: floatCount))
            }
            processPending()
            if frames.count >= 72_000 { break }
        }
        reader.cancelReading()
        return frames
    }
}