import Foundation
import Testing
@testable import Flayer

struct SubtitleStagingTests {
    @Test func explicitMPVFormatsPassThroughStaging() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = folder.appendingPathComponent("cache", isDirectory: true)
        for ext in ["sup", "idx", "lrc", "txt"] {
            let file = folder.appendingPathComponent("Movie.\(ext)")
            try Data().write(to: file)
            #expect(try WebDAVClient.subtitlePlaybackURL(for: file, in: cache) == file)
        }
        #expect(!FileManager.default.fileExists(atPath: cache.path))
    }

    @Test func stagingAcceptsAnExactCapHardLinkAndLeavesPlainSubtitleLinksAlone() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = FileManager.default
        let cache = folder.appendingPathComponent("cache", isDirectory: true)
        let original = try subtitle(named: "Example", in: folder)
        let limit = 64 * 1024 * 1024
        let handle = try FileHandle(forWritingTo: original)
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(limit))

        let hardLink = folder.appendingPathComponent("Episode.sc.srt.txt")
        try files.linkItem(at: original, to: hardLink)
        let staged = try WebDAVClient.subtitlePlaybackURL(for: hardLink, in: cache)
        let values = try staged.resourceValues(forKeys: [.fileSizeKey, .isSymbolicLinkKey])
        #expect(staged.lastPathComponent == "Episode.sc.srt")
        #expect(values.fileSize == limit)
        #expect(values.isSymbolicLink == false)

        let plain = folder.appendingPathComponent("Episode.srt")
        try Data("fixture".utf8).write(to: plain)
        let plainLink = folder.appendingPathComponent("LinkPlain.srt")
        try files.createSymbolicLink(at: plainLink, withDestinationURL: plain)
        #expect(try WebDAVClient.subtitlePlaybackURL(for: plainLink, in: cache) == plainLink)
    }

    @Test func throwingAfterStagingRemovesTheCopyAndKeepsTheOriginal() throws {
        enum LoadFailure: Error { case superseded, rejected }

        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = folder.appendingPathComponent("cache", isDirectory: true)
        let failures: [any Error] = [LoadFailure.superseded, LoadFailure.rejected, CancellationError()]
        for error in failures {
            let original = try subtitle(named: "Example", in: folder)
            let stagedURL = try WebDAVClient.subtitlePlaybackURL(for: original, in: cache)
            func rejectLoad() throws {
                let staged = StagedSubtitleFile(url: stagedURL)
                try withExtendedLifetime(staged) { throw error }
            }

            #expect(throws: (any Error).self) { try rejectLoad() }
            #expect(!FileManager.default.fileExists(atPath: stagedURL.deletingLastPathComponent().path))
            #expect(FileManager.default.fileExists(atPath: original.path))
        }
    }

    @Test func removedTracksReleaseTheirFoldersAndMediaCloseReleasesTheRest() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = folder.appendingPathComponent("cache", isDirectory: true)
        let first = try WebDAVClient.subtitlePlaybackURL(for: subtitle(named: "First", in: folder), in: cache)
        let second = try WebDAVClient.subtitlePlaybackURL(for: subtitle(named: "Second", in: folder), in: cache)
        var tracks = [first.path: StagedSubtitleFile(url: first), second.path: StagedSubtitleFile(url: second)]

        StagedSubtitleFile.releaseMissing(from: &tracks, activePaths: [second.path])
        #expect(!FileManager.default.fileExists(atPath: first.deletingLastPathComponent().path))
        #expect(FileManager.default.fileExists(atPath: second.path))

        tracks.removeAll()
        #expect(!FileManager.default.fileExists(atPath: second.deletingLastPathComponent().path))
    }

    @Test func aQualityHandoffKeepsTheCopyUntilItsNewTrackIsRemoved() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = folder.appendingPathComponent("cache", isDirectory: true)
        let stagedURL = try WebDAVClient.subtitlePlaybackURL(for: subtitle(named: "Example", in: folder), in: cache)
        var tracks = [stagedURL.path: StagedSubtitleFile(url: stagedURL)]

        do {
            let carried = tracks
            StagedSubtitleFile.releaseMissing(from: &tracks, activePaths: [])
            #expect(FileManager.default.fileExists(atPath: stagedURL.path))
            tracks = carried
        }
        #expect(FileManager.default.fileExists(atPath: stagedURL.path))
        StagedSubtitleFile.releaseMissing(from: &tracks, activePaths: [])
        #expect(!FileManager.default.fileExists(atPath: stagedURL.deletingLastPathComponent().path))
    }

    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    private func subtitle(named name: String, in folder: URL) throws -> URL {
        let url = folder.appendingPathComponent(name + ".srt.txt")
        try Data("test".utf8).write(to: url)
        return url
    }
}
