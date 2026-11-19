import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Flayer

@Suite("Artwork image validation and normalisation")
struct ArtworkImageNormalizerTests {
    private func properties(of data: Data) -> [CFString: Any] {
        let source = CGImageSourceCreateWithData(data as CFData, nil)!
        return CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
    }

    private func refused(_ data: Data) -> ArtworkImageError? {
        do { _ = try ArtworkImageNormalizer.normalize(data); return nil } catch { return error as? ArtworkImageError }
    }

    @Test func largePortraitIsScaledIntoTheBoxAndReencodedAsJPEG() throws {
        let result = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 2000, height: 3000))
        #expect(result.width == 600 && result.height == 900 && result.fileExtension == "jpg")
        let read = properties(of: result.data)
        #expect((read[kCGImagePropertyPixelWidth] as? Int) == 600 && (read[kCGImagePropertyPixelHeight] as? Int) == 900)
        #expect(result.data.count < ArtworkImageNormalizer.maximumInputBytes)
    }

    @Test func landscapeFitsTheBoxAndSmallPicturesAreNeverEnlarged() throws {
        let wide = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 1920, height: 1080))
        #expect(wide.width == 600 && wide.height == 338 || wide.width == 600 && wide.height == 337, "got \(wide.width)x\(wide.height)")
        let small = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.png(width: 200, height: 300))
        #expect(small.width == 200 && small.height == 300)
        let exact = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 600, height: 900))
        #expect(exact.width == 600 && exact.height == 900)
    }

    @Test func alphaKeepsPNGOtherwiseJPEG() throws {
        let opaque = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.png(width: 300, height: 450, alpha: false))
        #expect(opaque.fileExtension == "jpg")
        let transparent = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.png(width: 300, height: 450, alpha: true))
        #expect(transparent.fileExtension == "png")
        #expect(Array(transparent.data.prefix(4)) == [0x89, 0x50, 0x4E, 0x47])
    }

    @Test func metadataDoesNotSurvive() throws {
        let tagged: [CFString: Any] = [
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: "private note 4711", kCGImagePropertyExifDateTimeOriginal: "2024:03:15 14:22:33"],
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 12.5, kCGImagePropertyGPSLatitudeRef: "N", kCGImagePropertyGPSLongitude: 45.5, kCGImagePropertyGPSLongitudeRef: "E"],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "CameraMaker", kCGImagePropertyTIFFModel: "Model 9", kCGImagePropertyTIFFArtist: "Someone"],
            kCGImagePropertyIPTCDictionary: [kCGImagePropertyIPTCCaptionAbstract: "caption 4711"]
        ]
        let input = ArtworkTestSupport.jpeg(width: 800, height: 1200, properties: tagged)
        let before = properties(of: input)
        #expect(before[kCGImagePropertyGPSDictionary] != nil && before[kCGImagePropertyExifDictionary] != nil, "the test input really carries metadata")
        let output = try ArtworkImageNormalizer.normalize(input).data
        let after = properties(of: output)
        #expect(after[kCGImagePropertyGPSDictionary] == nil)
        #expect(after[kCGImagePropertyIPTCDictionary] == nil)
        let exif = after[kCGImagePropertyExifDictionary] as? [CFString: Any]
        #expect(exif?[kCGImagePropertyExifUserComment] == nil && exif?[kCGImagePropertyExifDateTimeOriginal] == nil)
        let tiff = after[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        #expect(tiff?[kCGImagePropertyTIFFMake] == nil && tiff?[kCGImagePropertyTIFFModel] == nil && tiff?[kCGImagePropertyTIFFArtist] == nil)
        for needle in ["private note 4711", "caption 4711", "CameraMaker", "Someone"] {
            #expect(output.range(of: Data(needle.utf8)) == nil, "\(needle) must not be in the bytes")
        }
    }

    @Test func exifOrientationIsAppliedBeforeTheMetadataIsDropped() throws {
        let rotated = ArtworkTestSupport.jpeg(width: 300, height: 200, properties: [kCGImagePropertyOrientation: 6])
        let result = try ArtworkImageNormalizer.normalize(rotated)
        #expect(result.width == 200 && result.height == 300, "got \(result.width)x\(result.height)")
        #expect((properties(of: result.data)[kCGImagePropertyOrientation] as? Int ?? 1) == 1)
    }

    // MARK: Hostile input

    @Test func truncatedFilesAreRefused() throws {
        let jpeg = ArtworkTestSupport.jpeg(width: 800, height: 1200)
        #expect(refused(jpeg.prefix(jpeg.count / 2)) == .truncated)
        #expect(refused(jpeg.prefix(jpeg.count - 400)) == .truncated)
        let png = ArtworkTestSupport.png(width: 800, height: 1200)
        #expect(refused(png.prefix(png.count / 2)) == .truncated)
        #expect(refused(png.prefix(40)) == .truncated)
        #expect(refused(Data(jpeg.prefix(3))) == .truncated)
    }

    @Test func nonImageBytesAreRefusedWhateverTheyAreCalled() throws {
        #expect(refused(Data()) == .empty)
        #expect(refused(Data("hello, this is not a picture".utf8)) == .notAnImage)
        #expect(refused(Data((0..<5000).map { UInt8(truncatingIfNeeded: $0 &* 131 &+ 7) })) == .notAnImage)
        let svg = #"<?xml version="1.0"?><svg xmlns="http://www.w3.org/2000/svg" width="600" height="900"><script>alert(1)</script><rect width="600" height="900"/></svg>"#
        #expect(refused(Data(svg.utf8)) == .notAnImage)
        #expect(refused(Data("<!doctype html><html><body><img src=x onerror=alert(1)></body></html>".utf8)) == .notAnImage)
        // The same bytes inside a file called poster.jpg are still refused: the name is never trusted.
        let folder = try ArtworkTestSupport.scratchFolder("imagecheck")
        defer { try? FileManager.default.removeItem(at: folder) }
        let svgFile = folder.appendingPathComponent("poster.jpg")
        try Data(svg.utf8).write(to: svgFile)
        #expect(throws: ArtworkImageError.notAnImage) { try ArtworkImageNormalizer.normalize(fileAt: svgFile) }
        let htmlFile = folder.appendingPathComponent("folder.png")
        try Data("<html><body>login</body></html>".utf8).write(to: htmlFile)
        #expect(throws: ArtworkImageError.notAnImage) { try ArtworkImageNormalizer.normalize(fileAt: htmlFile) }
    }

    @Test func aJPEGHeaderInFrontOfAnythingElseIsRefused() {
        let polyglot = Data([0xFF, 0xD8, 0xFF, 0xE0]) + Data("<svg onload=alert(1)>".utf8) + Data(repeating: 0, count: 200)
        #expect(refused(polyglot) != nil)
        let pngHeaderOnly = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + Data("IEND".utf8) + Data(repeating: 9, count: 30)
        #expect(refused(pngHeaderOnly) != nil)
    }

    @Test func realImagesOfOtherTypesAreNotAccepted() {
        let gif = Data("GIF89a".utf8) + Data(repeating: 0, count: 40)
        #expect(refused(gif) == .unsupportedType)
        let tiff = ArtworkTestSupport.encode(ArtworkTestSupport.drawnImage(width: 100, height: 150), type: .tiff)
        #expect(refused(tiff) == .unsupportedType)
    }

    @Test func oversizeInputIsRefusedByByteCount() throws {
        let big = Data([0xFF, 0xD8, 0xFF, 0xE0]) + Data(repeating: 0, count: ArtworkImageNormalizer.maximumInputBytes)
        #expect(refused(big) == .tooLarge)
        let folder = try ArtworkTestSupport.scratchFolder("imagecheck")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("huge.jpg")
        try big.write(to: file)
        #expect(throws: ArtworkImageError.tooLarge) { try ArtworkImageNormalizer.normalize(fileAt: file) }
    }

    @Test func hugeDimensionsAreRefusedBeforeDecoding() {
        // Real pictures that are small on disk but enormous in pixels.
        let tooWide = ArtworkTestSupport.flatJPEG(width: 20_000, height: 100)
        #expect(tooWide.count < 100_000)
        #expect(refused(tooWide) == .dimensionsTooLarge)
        let tooManyPixels = ArtworkTestSupport.flatJPEG(width: 6500, height: 6500)
        #expect(tooManyPixels.count < ArtworkImageNormalizer.maximumInputBytes)
        let started = Date()
        #expect(refused(tooManyPixels) == .dimensionsTooLarge)
        #expect(Date().timeIntervalSince(started) < 2, "refused from the header, not after decoding 42 million pixels")
        // Just under the pixel limit is fine.
        #expect(refused(ArtworkTestSupport.flatJPEG(width: 6000, height: 6000)) == nil)
    }

    @Test func aPNGWhoseHeaderClaimsSixtyThousandPixelsSquareIsRefused() {
        // Structurally valid chunks, a few dozen bytes on disk, IHDR says 60000 x 60000.
        let started = Date()
        #expect(refused(Self.pngClaiming(width: 60_000, height: 60_000)) != nil)
        #expect(refused(Self.pngClaiming(width: 8000, height: 8000)) != nil)
        #expect(Date().timeIntervalSince(started) < 2)
    }

    @Test func tinyPicturesAreRefused() {
        #expect(refused(ArtworkTestSupport.png(width: 1, height: 1)) == .tooSmall)
        #expect(refused(ArtworkTestSupport.jpeg(width: 20, height: 400)) == .tooSmall)
    }

    @Test func filesThatAreNotRegularFilesAreRefused() throws {
        let folder = try ArtworkTestSupport.scratchFolder("imagecheck")
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(throws: ArtworkImageError.unreadable) { try ArtworkImageNormalizer.normalize(fileAt: folder) }
        #expect(throws: ArtworkImageError.unreadable) { try ArtworkImageNormalizer.normalize(fileAt: folder.appendingPathComponent("missing.jpg")) }
        #expect(throws: ArtworkImageError.unreadable) { try ArtworkImageNormalizer.normalize(fileAt: URL(string: "https://example.invalid/p.jpg")!) }
        let empty = folder.appendingPathComponent("empty.jpg")
        FileManager.default.createFile(atPath: empty.path, contents: Data())
        #expect(throws: ArtworkImageError.empty) { try ArtworkImageNormalizer.normalize(fileAt: empty) }
        // A symbolic link to a good picture is followed; to a folder it is not.
        let real = folder.appendingPathComponent("real.jpg")
        try ArtworkTestSupport.jpeg().write(to: real)
        let link = folder.appendingPathComponent("link.jpg")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        #expect((try? ArtworkImageNormalizer.normalize(fileAt: link)) != nil)
        let dirLink = folder.appendingPathComponent("dirlink.jpg")
        try FileManager.default.createSymbolicLink(at: dirLink, withDestinationURL: folder)
        #expect(throws: ArtworkImageError.unreadable) { try ArtworkImageNormalizer.normalize(fileAt: dirLink) }
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg)) func webpIsAcceptedWhenFFmpegCanMakeOne() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("imagecheck")
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("in.png")
        try ArtworkTestSupport.png(width: 400, height: 600).write(to: source)
        let webp = folder.appendingPathComponent("out.webp")
        let result = try await BackendProcess.run(executable: try #require(ArtworkTestSupport.ffmpeg), arguments: ["-v", "error", "-y", "-i", source.path, webp.path], timeout: 30)
        guard result.status == 0 else { return }   // this ffmpeg has no WebP encoder: nothing to test
        let normalized = try ArtworkImageNormalizer.normalize(fileAt: webp)
        #expect(normalized.width == 400 && normalized.height == 600)
        let data = try Data(contentsOf: webp)
        #expect(refused(data.prefix(data.count / 2)) == .truncated)
    }

    // MARK: Fixtures

    /// A structurally valid PNG whose IHDR claims the given size; the pixel data is a single empty stream.
    private static func pngClaiming(width: UInt32, height: UInt32) -> Data {
        func chunk(_ type: String, _ body: [UInt8]) -> [UInt8] {
            var out: [UInt8] = []
            out += be(UInt32(body.count))
            let typeAndBody = Array(type.utf8) + body
            out += typeAndBody
            out += be(crc32(typeAndBody))
            return out
        }
        func be(_ value: UInt32) -> [UInt8] { [UInt8(value >> 24), UInt8((value >> 16) & 255), UInt8((value >> 8) & 255), UInt8(value & 255)] }
        var bytes: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        bytes += chunk("IHDR", be(width) + be(height) + [8, 2, 0, 0, 0])
        bytes += chunk("IDAT", [0x78, 0x9C, 0x03, 0x00, 0x00, 0x00, 0x00, 0x01])
        bytes += chunk("IEND", [])
        return Data(bytes)
    }

    private static func crc32(_ bytes: [UInt8]) -> UInt32 {
        var table = [UInt32](repeating: 0, count: 256)
        for n in 0..<256 {
            var c = UInt32(n)
            for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1 }
            table[n] = c
        }
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes { crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
        return crc ^ 0xFFFF_FFFF
    }
}
