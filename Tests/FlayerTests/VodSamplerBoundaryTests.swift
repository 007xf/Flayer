import Foundation
import Testing
@testable import Flayer

extension DriveStubSerial {
    @Suite("VOD sampling carries the configured catalogue boundary into a clear playlist")
    struct VodSamplerBoundaryTests {

        private func fixtureLine(base: URL, manifest: URL) async throws -> VodLineProbeResult {
            let name = "晴空物语" // l10n-ignore
            let source = VodSource(name: "示例源 A", baseURL: base) // l10n-ignore
            let entry = VodEpisode(number: 1, label: "1", streamURL: manifest)
            let offer = VodOffer(source: source, vodID: "1", title: name, year: nil,
                                 lines: [.init(index: 0, name: "clear", episodes: [entry])], detailLoaded: true)
            let title = VodTitle(id: "fixture", titleKey: "fixture", title: name, year: nil, offers: [offer])
            let sampler = VodProbe(configuration: { _ in DriveStubProtocol.configuration })
            let results = await sampler.probe(title: title)
            return try #require(results.first)
        }

        @Test func configuredCatalogueOriginIsUsedForDeclaredKeyMetadataWithoutFetchingAKey() async throws {
            let catalog = try #require(URL(string: "https://catalog.example.invalid"))
            let home = try #require(URL(string: "https://192.168.40.23"))
            let manifest = try #require(URL(string: "https://media.example.invalid/film.m3u8"))
            let keyReference = home.appendingPathComponent("declared-key")
            let segment = manifest.deletingLastPathComponent().appendingPathComponent("clip.seg")
            // Only metadata and an opaque dummy segment. No real key bytes, cryptography or sockets.
            let media = Data("#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXT-X-KEY:METHOD=AES-128,URI=\"\(keyReference.absoluteString)\"\n#EXTINF:4,\nclip.seg\n#EXT-X-ENDLIST\n".utf8)
            defer { DriveStubProtocol.install(answers: []) }
            for (base, ownSource) in [(catalog, false), (home, true)] {
                DriveStubProtocol.install { request in
                    switch request.url {
                    case manifest: return .init(body: media, headers: ["Content-Type": "application/vnd.apple.mpegurl"])
                    case segment: return .init(body: Data(repeating: 0xe3, count: 256), headers: ["Content-Type": "application/octet-stream"])
                    default: return .init(status: 404)
                    }
                }
                let line = try await fixtureLine(base: base, manifest: manifest)
                #expect(!line.playable)
                #expect(line.requiresPlaybackVerification == ownSource)
                #expect((line.failure == nil) == ownSource)
                let observed = DriveStubProtocol.requests.compactMap(\.url)
                #expect(observed == (ownSource ? [manifest, segment] : [manifest]))
                #expect(!observed.contains(keyReference))
            }
        }

        @Test func configuredCatalogueOriginIsUsedForVariantSelectionInAMasterPlaylist() async throws {
            let catalog = try #require(URL(string: "https://catalog.example.invalid"))
            let home = try #require(URL(string: "https://192.168.40.23"))
            let manifest = try #require(URL(string: "https://media.example.invalid/film.m3u8"))
            let variant = home.appendingPathComponent("rendition.m3u8")
            let segment = manifest.deletingLastPathComponent().appendingPathComponent("clip.ts")
            let master = Data("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=500000,RESOLUTION=1280x720\n\(variant.absoluteString)\n".utf8)
            let child = Data("#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\n\(segment.absoluteString)\n#EXT-X-ENDLIST\n".utf8)
            var packet = Data(repeating: 0, count: 188)
            packet.replaceSubrange(0..<8, with: [0x47,0x41,0,0x10,0,0,1,0xe0] as [UInt8])
            let sample = packet + packet + packet
            defer { DriveStubProtocol.install(answers: []) }
            for (base, ownSource) in [(catalog, false), (home, true)] {
                DriveStubProtocol.install { request in
                    switch request.url {
                    case manifest: return .init(body: master, headers: ["Content-Type": "application/vnd.apple.mpegurl"])
                    case variant: return .init(body: child, headers: ["Content-Type": "application/vnd.apple.mpegurl"])
                    case segment: return .init(body: sample, headers: ["Content-Type": "video/mp2t"])
                    default: return .init(status: 404)
                    }
                }
                let line = try await fixtureLine(base: base, manifest: manifest)
                #expect(line.playable == ownSource)
                #expect(!line.requiresPlaybackVerification)
                if ownSource { #expect(line.resolutionHeight == 720) }
                #expect(DriveStubProtocol.requests.compactMap(\.url) == (ownSource ? [manifest, variant, segment] : [manifest]))
            }
        }

        @Test func configuredSourceRatherThanMediaCDNDefinesSamplingScope() async throws {
            // Every URL is a value consumed by DriveStubProtocol. No sockets, DNS or live providers.
            let manifest = try #require(URL(string: "https://media.example.invalid/sample.m3u8"))
            let documentedHost = try #require(URL(string: "https://192.0.2.1"))
            let segment = documentedHost.appendingPathComponent("sample.ts")
            let clearPlaylist = Data("#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXTINF:1,\n\(segment.absoluteString)\n#EXT-X-ENDLIST\n".utf8)
            var packet = Data(repeating: 0, count: 188)
            packet.replaceSubrange(0..<8, with: [0x47,0x41,0,0x10,0,0,1,0xe0] as [UInt8])
            let sample = packet + packet + packet
            let publicSource = try #require(URL(string: "https://catalog.example.invalid"))
            defer { DriveStubProtocol.install(answers: []) }
            for (base, permitted) in [(publicSource, false), (documentedHost, true)] {
                DriveStubProtocol.install { request in
                    switch request.url {
                    case manifest: return .init(body: clearPlaylist, headers: ["Content-Type": "application/vnd.apple.mpegurl"])
                    case segment: return .init(body: sample, headers: ["Content-Type": "video/mp2t"])
                    default: return .init(status: 404)
                    }
                }
                let line = try await fixtureLine(base: base, manifest: manifest)
                #expect(line.playable == permitted)
                let observed = DriveStubProtocol.requests.compactMap(\.url)
                #expect(observed == (permitted ? [manifest, segment] : [manifest]))
            }
        }
    }
}
