import Foundation
import Testing
@testable import Flayer

/// Frames here are drawn with arithmetic; nothing is read from disk.
@Suite("Poster frame scoring, cropping and HDR conversion")
struct PosterFrameTests {
    static func solid(_ r: UInt8, _ g: UInt8, _ b: UInt8, width: Int = 64, height: Int = 36) -> RGBFrame {
        RGBFrame(width: width, height: height, pixels: (0..<(width * height)).flatMap { _ in [r, g, b] })!
    }

    /// Coloured blocks with edges: contrast, colour and sharpness all present.
    static func busy(width: Int = 96, height: Int = 54) -> RGBFrame {
        var pixels: [UInt8] = []
        for y in 0..<height {
            for x in 0..<width {
                let block = ((x / 8) + (y / 6)) % 4
                switch block {
                case 0: pixels += [220, 60, 40]
                case 1: pixels += [40, 140, 220]
                case 2: pixels += [240, 220, 90]
                default: pixels += [30, 40, 70]
                }
            }
        }
        return RGBFrame(width: width, height: height, pixels: pixels)!
    }

    // MARK: Scoring

    @Test func blackWhiteAndFlatFramesAreRejected() {
        #expect(PosterFrameScorer.score(Self.solid(0, 0, 0)).rejection == .nearBlack)
        #expect(PosterFrameScorer.score(Self.solid(250, 250, 250)).rejection == .nearWhite)
        #expect(PosterFrameScorer.score(Self.solid(120, 90, 60)).rejection == .nearUniform)
        // Nearly black with a faint mark is still near black.
        var pixels = Self.solid(4, 4, 4).pixels
        pixels[0] = 40
        #expect(PosterFrameScorer.score(RGBFrame(width: 64, height: 36, pixels: pixels)!).rejection == .nearBlack)
    }

    @Test func aBusyColourFrameIsAcceptedAndOutscoresAFlatGreyOne() {
        let busy = PosterFrameScorer.score(Self.busy())
        #expect(busy.isAcceptable)
        // A soft grey ramp: acceptable exposure, but little colour and no edges.
        let width = 96, height = 54
        var ramp: [UInt8] = []
        for _ in 0..<height { for x in 0..<width { let v = UInt8(90 + x / 2); ramp += [v, v, v] } }
        let soft = PosterFrameScorer.score(RGBFrame(width: width, height: height, pixels: ramp)!)
        #expect(soft.isAcceptable)
        #expect(busy.value > soft.value)
        #expect(busy.saturation > soft.saturation && busy.sharpness > soft.sharpness)
    }

    @Test func scoringIsDeterministic() {
        #expect(PosterFrameScorer.score(Self.busy()) == PosterFrameScorer.score(Self.busy()))
    }

    // MARK: PPM and cropping

    @Test func ppmWithEightBitSamplesIsParsedWithCommentsAndOddWhitespace() throws {
        var data = Data("P6\n# made by a test\n2 1\n255\n".utf8)
        data.append(contentsOf: [1, 2, 3, 250, 251, 252])
        let parsed = try #require(RGBFrame.parsePPM(data))
        #expect(parsed.width == 2 && parsed.height == 1)
        #expect(parsed.frame?.pixels == [1, 2, 3, 250, 251, 252] && parsed.wide == nil)
    }

    @Test func ppmWithSixteenBitSamplesKeepsFullPrecision() throws {
        var data = Data("P6\n1 1\n65535\n".utf8)
        data.append(contentsOf: [0x12, 0x34, 0xFF, 0xFF, 0x00, 0x01])
        let parsed = try #require(RGBFrame.parsePPM(data))
        #expect(parsed.wide == [0x1234, 0xFFFF, 0x0001] && parsed.frame == nil)
    }

    @Test func malformedOrTruncatedPPMIsRefused() {
        #expect(RGBFrame.parsePPM(Data("P5\n1 1\n255\n\0".utf8)) == nil)
        #expect(RGBFrame.parsePPM(Data("P6\n4 4\n255\n\0\0\0".utf8)) == nil)
        #expect(RGBFrame.parsePPM(Data("P6\n0 4\n255\n".utf8)) == nil)
        #expect(RGBFrame.parsePPM(Data("P6\n99999 99999\n255\n".utf8)) == nil)
        #expect(RGBFrame.parsePPM(Data()) == nil)
    }

    @Test func blackBarsAreCroppedAndRealDarkContentIsNot() throws {
        // 40 x 30 picture with 6 black rows above and below and 4 black columns left and right.
        let width = 48, height = 42
        var pixels = [UInt8](repeating: 0, count: width * height * 3)
        for y in 6..<(height - 6) { for x in 4..<(width - 4) { let i = (y * width + x) * 3; pixels[i] = 200; pixels[i + 1] = 120; pixels[i + 2] = 60 } }
        let cropped = RGBFrame(width: width, height: height, pixels: pixels)!.croppingBlackBars()
        #expect(cropped.width == 40 && cropped.height == 30)
        // A frame with no bars is returned as it is, and so is a frame that is black all over.
        #expect(Self.busy().croppingBlackBars() == Self.busy())
        #expect(Self.solid(0, 0, 0).croppingBlackBars().width == 64)
    }

    // MARK: HDR

    /// PQ encoding of an absolute luminance in nits (the inverse of the EOTF the converter uses).
    static func pqCode(nits: Double) -> UInt16 {
        let m1 = 2610.0 / 16384, m2 = 2523.0 / 4096 * 128, c1 = 3424.0 / 4096, c2 = 2413.0 / 4096 * 32, c3 = 2392.0 / 4096 * 32
        let y = pow(nits / 10_000, m1)
        return UInt16(((pow((c1 + c2 * y) / (1 + c3 * y), m2)) * 65535).rounded())
    }

    private func convert(grey nits: Double) -> UInt8 {
        let code = Self.pqCode(nits: nits)
        let frame = PosterHDRConversion.toneMap(wide: [code, code, code], width: 1, height: 1, transfer: .pq)!
        return frame.pixels[0]
    }

    @Test func pqDiffuseWhiteIsBrightNotWashedOut() {
        // Treating the PQ code of 203 nits as an sRGB value would give about 148 of 255: the washed-out look.
        let code = Double(Self.pqCode(nits: 203)) / 65535
        #expect(abs(code - 0.58) < 0.01)
        #expect(convert(grey: 203) >= 220)
        #expect(convert(grey: 1000) >= 250)
        #expect(convert(grey: 0.001) <= 2)
    }

    @Test func pqConversionIsMonotonicAndStaysInRange() {
        var last = 0
        for nits in stride(from: 0.0, through: 4000, by: 25) {
            let value = Int(convert(grey: nits))
            #expect(value >= last)
            last = value
        }
    }

    @Test func pqSaturatedColourKeepsItsHueAndDoesNotOverflow() {
        // A strong BT.2020 red at 200 nits.
        let red = Self.pqCode(nits: 200), zero = Self.pqCode(nits: 0)
        let frame = PosterHDRConversion.toneMap(wide: [red, zero, zero], width: 1, height: 1, transfer: .pq)!
        #expect(frame.pixels[0] > 200 && frame.pixels[1] < 90 && frame.pixels[2] < 110)
    }

    @Test func hlgWhiteAndBlack() {
        func hlg(_ v: Double) -> UInt16 { UInt16((v * 65535).rounded()) }
        // HLG signal 0.75 is about 203 nits on a 1000-nit display; 1.0 is the peak.
        let white = PosterHDRConversion.toneMap(wide: [hlg(0.75), hlg(0.75), hlg(0.75)], width: 1, height: 1, transfer: .hlg)!.pixels[0]
        let peak = PosterHDRConversion.toneMap(wide: [hlg(1), hlg(1), hlg(1)], width: 1, height: 1, transfer: .hlg)!.pixels[0]
        let black = PosterHDRConversion.toneMap(wide: [0, 0, 0], width: 1, height: 1, transfer: .hlg)!.pixels[0]
        #expect(white >= 200 && peak >= 250 && black == 0)
    }

    @Test func toneMapRefusesAMismatchedBuffer() {
        #expect(PosterHDRConversion.toneMap(wide: [1, 2], width: 1, height: 1, transfer: .pq) == nil)
    }

    // MARK: ffprobe output

    @Test func probeJSONIsReadForHDRAndDolbyVision() throws {
        let hdr = """
        {"streams":[{"width":3840,"height":2160,"color_space":"bt2020nc","color_transfer":"smpte2084","color_primaries":"bt2020"}],"format":{"duration":"7260.5"}}
        """
        let info = try #require(PosterFrameSampler.parseProbe(Data(hdr.utf8)))
        #expect(info.width == 3840 && info.hdrTransfer == .pq && info.duration == 7260.5 && !info.isUnrenderable)
        let dolby = """
        {"streams":[{"width":1920,"height":1080,"duration":"60.0","side_data_list":[{"side_data_type":"DOVI configuration record","dv_profile":5}]}]}
        """
        let dv = try #require(PosterFrameSampler.parseProbe(Data(dolby.utf8)))
        #expect(dv.isUnrenderable && dv.duration == 60 && dv.hdrTransfer == nil)
        #expect(PosterFrameSampler.parseProbe(Data("{}".utf8)) == nil)
        #expect(PosterFrameSampler.parseProbe(Data("not json".utf8)) == nil)
    }

    @Test func untaggedHighDefinitionVideoGetsTheBT709Matrix() {
        var info = PosterVideoInfo()
        info.width = 1920; info.height = 1080
        #expect(PosterFrameSampler.filter(for: info).contains("in_color_matrix=bt709"))
        info.colorSpace = "bt2020nc"
        #expect(PosterFrameSampler.filter(for: info).contains("in_color_matrix=bt2020"))
        info.colorSpace = "smpte170m"
        #expect(!PosterFrameSampler.filter(for: info).contains("in_color_matrix"))
    }
}
