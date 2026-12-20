import Foundation
import Testing
@testable import Flayer

@Suite("Native libmpv playback snapshot metadata", .serialized)
struct MPVSnapshotMetadataTests {
    private static var canRun: Bool {
        FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/ffmpeg")
            && MPVBackend.defaultLibraryCandidates.contains { FileManager.default.fileExists(atPath: $0) }
    }

    private func movie(_ dir: URL, _ name: String, chapters: Int) throws -> URL {
        let metadata = dir.appendingPathComponent(name + ".ffmeta")
        let text = ";FFMETADATA1\n" + (0..<chapters).map {
            "[CHAPTER]\nTIMEBASE=1/1000\nSTART=\($0 * 20)\nEND=\(($0 + 1) * 20)\ntitle=\(name)-\($0)\n"
        }.joined()
        try text.write(to: metadata, atomically: true, encoding: .utf8)
        let url = dir.appendingPathComponent(name + ".mkv")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        p.arguments = ["-nostdin", "-loglevel", "error", "-f", "lavfi", "-i", "color=s=64x64:r=5:d=6",
                       "-f", "ffmetadata", "-i", metadata.path, "-map", "0:v", "-map_chapters", "1",
                       "-c:v", "mpeg4", "-threads", "1", "-metadata:s:v:0", "title=" + name, url.path]
        try p.run(); p.waitUntilExit()
        try #require(p.terminationStatus == 0)
        return url
    }

    // Inspect both arrays while they're alive (comparing addresses saved after either array
    // was released could accidentally pass). Only used for nonempty immutable snapshots.
    private func sharesBuffer<T>(_ a: [T], _ b: [T]) -> Bool {
        guard !a.isEmpty, !b.isEmpty else { return false }
        return a.withUnsafeBufferPointer { x in b.withUnsafeBufferPointer { y in x.baseAddress == y.baseAddress } }
    }

    @Test(.enabled(if: canRun))
    func unchangedMetadataIsSharedAndRemainsCorrectAcrossSeeksTrackChangesAndReload() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-snapshot-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = try movie(dir, "featureA", chapters: 128)
        let b = try movie(dir, "featureB", chapters: 3)
        let plain = try movie(dir, "featureC", chapters: 0)
        let subtitle = dir.appendingPathComponent("added.srt")
        try "1\n00:00:00,000 --> 00:00:03,000\nsample\n".write(to: subtitle, atomically: true, encoding: .utf8)
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, frameWidth: 64, frameHeight: 64))
        do {
            try await backend.load(url: a, autoplay: false)
            try await backend.waitUntilReady()
            let initial = await backend.playbackSnapshot()
            try #require(initial.chapters.count == 128)
            try #require(initial.chapters.last?.title == "featureA-127")
            try #require(initial.tracks.count == 1)
            try #require(initial.tracks.first?.title == "featureA")

            let stable = await backend.playbackSnapshot()
            #expect(sharesBuffer(initial.tracks, stable.tracks))
            #expect(sharesBuffer(initial.chapters, stable.chapters))

            for target in [1.8, 0.2, 4.0, 0.8] {
                try await backend.seek(to: target)
                let snap = await backend.playbackSnapshot()
                #expect(snap.tracks == initial.tracks)
                #expect(snap.chapters == initial.chapters)
            }
            try await backend.loadSubtitle(url: subtitle)
            let selected = try await backend.currentTrackList() // synchronous native refresh after the command
            #expect(selected.contains { $0.kind == "sub" && $0.selected && $0.external })
            #expect(initial.tracks.count == 1) // old snapshot has not changed under the consumer
            let withSub = await backend.playbackSnapshot()
            #expect(withSub.tracks == selected)
            #expect(sharesBuffer(initial.chapters, withSub.chapters))
            try await backend.selectTrack(kind: "sub", id: nil)
            let deselected = try await backend.currentTrackList()
            #expect(!deselected.contains { $0.kind == "sub" && $0.selected })
            #expect(withSub.tracks.contains { $0.kind == "sub" && $0.selected })

            try await backend.load(url: b, autoplay: false)
            try await backend.waitUntilReady()
            let next = await backend.playbackSnapshot()
            #expect(next.generation != initial.generation)
            #expect(next.tracks.map(\.title) == ["featureB"])
            #expect(next.chapters.map(\.title) == ["featureB-0", "featureB-1", "featureB-2"])
            #expect(initial.chapters.count == 128 && initial.chapters.first?.title == "featureA-0")
            try await backend.load(url: plain, autoplay: false)
            try await backend.waitUntilReady()
            let noChapters = await backend.playbackSnapshot()
            #expect(noChapters.tracks.map(\.title) == ["featureC"] && noChapters.chapters.isEmpty)
            try await backend.stop()
            await backend.close()
        } catch { await backend.close(); throw error }
    }
}

extension MPVSnapshotMetadataTests {
    @Test func absentChapterNameUsesTheReadersLanguageButAnExplicitEmptyNameIsPreserved() {
        let observed = MPVObservedChapters(.array([
            .object(["time": .number(0)]),
            .object(["time": .number(12.5), "title": .string("")]),
            .object(["time": .number(21), "title": .string("Original")])
        ]))
        let zh = FlayerL10n.$override.withValue(.zhHans) { observed.snapshot() }
        let en = FlayerL10n.$override.withValue(.en) { observed.snapshot() }
        let wantEN = FlayerL10n.$override.withValue(.en) { FL("章节 \(1)") }
        #expect(zh.map(\.title) == ["章节 1", "", "Original"])
        #expect(en.map(\.title) == [wantEN, "", "Original"])
        #expect(en.map(\.id) == [0, 1, 2] && en.map(\.time) == [0, 12.5, 21])
        #expect(MPVObservedChapters(.null).snapshot().isEmpty)
    }
}


extension MPVSnapshotMetadataTests {
    @Test func chapterProjectionReusesUnchangedValuesButNotRenamedRetimedReorderedOrRemovedChapters() {
        var projection = MPVModelChapterProjection()
        let native = [
            MPVChapter(id: 0, title: "Intro", time: 0),
            MPVChapter(id: 1, title: "Credits", time: 20)
        ]
        let first = projection.chapters(for: native)
        let repeated = projection.chapters(for: native.map { $0 })
        #expect(sharesBuffer(first, repeated))
        #expect(first == [.init(id: 0, title: "Intro", start: 0), .init(id: 1, title: "Credits", start: 20)])
        let changed = projection.chapters(for: [.init(id: 1, title: "Outro", time: 25), native[0]])
        #expect(changed == [.init(id: 1, title: "Outro", start: 25), first[0]])
        #expect(first[1].title == "Credits" && first[1].start == 20)
        #expect(projection.chapters(for: []).isEmpty)
        #expect(projection.chapters(for: native) == first)
    }
}
