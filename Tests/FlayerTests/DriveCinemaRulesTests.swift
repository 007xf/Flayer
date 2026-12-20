import Foundation
import Testing
@testable import Flayer

@MainActor
@Suite("Drive cinema rules and actions")
struct DriveCinemaRulesTests {
    private let driveID = "webdav-home"
    private let root = URL(string: "https://dav.example.com/")!

    private func remoteEntry(_ name: String, _ kind: NetworkShareEntry.Kind = .media) -> NetworkShareEntry {
        NetworkShareEntry(url: root.appendingPathComponent("Movies").appendingPathComponent(name), name: name, kind: kind, size: 1_000, modified: nil)
    }

    private func localEntry(_ path: String, _ kind: NetworkShareEntry.Kind = .media) -> NetworkShareEntry {
        NetworkShareEntry(url: URL(fileURLWithPath: path), name: (path as NSString).lastPathComponent, kind: kind, size: 1_000, modified: nil)
    }

    private var drives: [CinemaConnectableDrive] {
        [CinemaConnectableDrive(id: driveID, displayName: "Home WebDAV", kind: .webDAV, rootURL: root, isAlreadyAdded: false)]
    }

    // MARK: Which target an item stands for

    @Test func anItemMapsToAFolderOrAVideoTargetAndNothingElse() {
        let folder = localEntry("/Volumes/Media/Movies", .folder), video = localEntry("/Volumes/Media/Movies/a.mp4")
        #expect(DriveCinemaRules.target(for: folder, kind: .folder, driveID: nil) == .localFolder(folder.url))
        #expect(DriveCinemaRules.target(for: video, kind: .video, driveID: nil) == .localFile(video.url))
        let remoteFolder = remoteEntry("Series", .folder), remoteVideo = remoteEntry("a.mp4")
        #expect(DriveCinemaRules.target(for: remoteFolder, kind: .folder, driveID: driveID) == .remoteFolder(driveID: driveID, url: remoteFolder.url, itemID: nil, name: "Series"))
        #expect(DriveCinemaRules.target(for: remoteVideo, kind: .video, driveID: driveID) == .remoteFile(driveID: driveID, entry: remoteVideo))
        #expect(DriveCinemaRules.target(for: remoteVideo, kind: .video, driveID: nil) == nil, "a remote item without its drive cannot be mapped")
        #expect(DriveCinemaRules.target(for: video, kind: .subtitle, driveID: nil) == nil)
        #expect(DriveCinemaRules.target(for: video, kind: .audio, driveID: nil) == nil)
    }

    // MARK: Local folders

    @Test func aLocalFolderIsInTheCinemaWhenASourceHasTheSameKindVolumeAndPath() {
        let wanted = CinemaSource(id: "s1", kind: .localFolder, name: "Movies", path: "/fixture/Movies")
        let snapshot = DriveCinemaSnapshot(sources: [wanted, CinemaSource(id: "s2", kind: .localFolder, name: "Other", path: "/fixture/Other")])
        let target = DriveCinemaTarget.localFolder(URL(fileURLWithPath: "/fixture/Movies", isDirectory: true))
        let found = DriveCinemaRules.resolve(target, in: snapshot, localSource: { _ in wanted }, stableURL: { _ in nil })
        #expect(found == DriveCinemaResolution(kind: .localFolder, sourceIDs: ["s1"]) && found?.state == .isInCinema)
        let missing = DriveCinemaRules.resolve(target, in: DriveCinemaSnapshot(sources: [snapshot.sources[1]]), localSource: { _ in wanted }, stableURL: { _ in nil })
        #expect(missing?.state == .canAdd && missing?.sourceIDs.isEmpty == true)
    }

    @Test func aRemovableVolumeMatchesOnItsVolumeIdentityAndRelativePathNotItsMountPoint() {
        let wanted = CinemaSource(id: "usb", kind: .removableVolume, name: "Movies", path: "Movies", volumeUUID: "UUID-1", volumeName: "Disk")
        let same = CinemaSource(id: "stored", kind: .removableVolume, name: "Old name", path: "Movies", volumeUUID: "UUID-1", volumeName: "Renamed")
        let otherDisk = CinemaSource(id: "other", kind: .removableVolume, name: "Movies", path: "Movies", volumeUUID: "UUID-2")
        let target = DriveCinemaTarget.localFolder(URL(fileURLWithPath: "/Volumes/Disk/Movies", isDirectory: true))
        let found = DriveCinemaRules.resolve(target, in: DriveCinemaSnapshot(sources: [otherDisk, same]), localSource: { _ in wanted }, stableURL: { _ in nil })
        #expect(found?.sourceIDs == ["stored"] && found?.state == .isInCinema)
        let none = DriveCinemaRules.resolve(target, in: DriveCinemaSnapshot(sources: [otherDisk]), localSource: { _ in wanted }, stableURL: { _ in nil })
        #expect(none?.state == .canAdd)
    }

    @Test func aMountedShareFolderMatchesAMountedShareSourceOnly() {
        let wanted = CinemaSource(id: "share", kind: .mountedShare, name: "Media", path: "/Volumes/Media/Movies")
        let asLocal = CinemaSource(id: "local", kind: .localFolder, name: "Media", path: "/Volumes/Media/Movies")
        let target = DriveCinemaTarget.localFolder(URL(fileURLWithPath: "/Volumes/Media/Movies", isDirectory: true))
        let found = DriveCinemaRules.resolve(target, in: DriveCinemaSnapshot(sources: [asLocal]), localSource: { _ in wanted }, stableURL: { _ in nil })
        #expect(found?.state == .canAdd, "the same path as another kind of source is not the same source")
        let same = DriveCinemaRules.resolve(target, in: DriveCinemaSnapshot(sources: [asLocal, wanted]), localSource: { _ in wanted }, stableURL: { _ in nil })
        #expect(same?.sourceIDs == ["share"])
    }

    @Test func aFolderTheCinemaCannotResolveHasNoItem() {
        let target = DriveCinemaTarget.localFolder(URL(fileURLWithPath: "/", isDirectory: true))
        #expect(DriveCinemaRules.resolve(target, in: DriveCinemaSnapshot(), localSource: { _ in nil }, stableURL: { _ in nil }) == nil)
    }

    // MARK: Drive folders

    @Test func aDriveFolderIsInTheCinemaWhenASourceOfThatDriveHasItsAddress() {
        let folder = remoteEntry("Series", .folder)
        let target = DriveCinemaTarget.remoteFolder(driveID: driveID, url: folder.url, itemID: nil, name: "Series")
        let source = CinemaSource(id: "r1", kind: .webDAV, name: "Series", path: folder.url.absoluteString, shareID: driveID)
        let otherDrive = CinemaSource(id: "r2", kind: .webDAV, name: "Series", path: folder.url.absoluteString, shareID: "webdav-other")
        let found = DriveCinemaRules.resolve(target, in: DriveCinemaSnapshot(sources: [otherDrive, source], connectable: drives), localSource: { _ in nil }, stableURL: { _ in nil })
        #expect(found == DriveCinemaResolution(kind: .webDAV, sourceIDs: ["r1"]))
        let absent = DriveCinemaRules.resolve(target, in: DriveCinemaSnapshot(sources: [otherDrive], connectable: drives), localSource: { _ in nil }, stableURL: { _ in nil })
        #expect(absent?.state == .canAdd && absent?.kind == .webDAV)
    }

    @Test func aDriveThatIsNotConnectableGivesNoItemAtAll() {
        let folder = remoteEntry("Series", .folder), video = remoteEntry("a.mp4")
        let snapshot = DriveCinemaSnapshot(connectable: [])
        #expect(DriveCinemaRules.resolve(.remoteFolder(driveID: driveID, url: folder.url, itemID: nil, name: nil), in: snapshot, localSource: { _ in nil }, stableURL: { _ in video.url }) == nil)
        #expect(DriveCinemaRules.resolve(.remoteFile(driveID: driveID, entry: video), in: snapshot, localSource: { _ in nil }, stableURL: { _ in video.url }) == nil)
    }

    // MARK: Videos

    @Test func aLocalVideoIsInTheCinemaThroughEveryEntryWithItsAddress() {
        let url = URL(fileURLWithPath: "/fixture/Movies/a.mp4")
        let entries = [CinemaEntry(id: "e1", title: "a", stableURL: url), CinemaEntry(id: "e2", title: "a", stableURL: url),
                       CinemaEntry(id: "e3", title: "b", stableURL: URL(fileURLWithPath: "/fixture/Movies/b.mp4"))]
        let found = DriveCinemaRules.resolve(.localFile(url), in: DriveCinemaSnapshot(entries: entries), localSource: { _ in nil }, stableURL: { _ in nil })
        #expect(found?.entryIDs == ["e1", "e2"] && found?.state == .isInCinema, "removing takes out every copy of it")
        let none = DriveCinemaRules.resolve(.localFile(url), in: DriveCinemaSnapshot(entries: [entries[2]]), localSource: { _ in nil }, stableURL: { _ in nil })
        #expect(none?.state == .canAdd)
    }

    @Test func aDriveVideoIsInTheCinemaThroughItsStableAddress() {
        let video = remoteEntry("a.mp4")
        let stable = URL(string: "https://dav.example.com/Movies/stable-a.mp4")!
        let snapshot = DriveCinemaSnapshot(entries: [CinemaEntry(id: "e1", title: "a", stableURL: stable), CinemaEntry(id: "e2", title: "x", stableURL: video.url)], connectable: drives)
        let found = DriveCinemaRules.resolve(.remoteFile(driveID: driveID, entry: video), in: snapshot, localSource: { _ in nil }, stableURL: { _ in stable })
        #expect(found == DriveCinemaResolution(kind: .webDAV, entryIDs: ["e1"]))
        #expect(DriveCinemaRules.resolve(.remoteFile(driveID: driveID, entry: video), in: snapshot, localSource: { _ in nil }, stableURL: { _ in nil }) == nil,
                "no stable address, no item")
    }

    @Test func theItemExistsOnlyWithTheCinemaSwitchOn() {
        let resolution = DriveCinemaResolution(kind: .webDAV)
        #expect(DriveCinemaRules.offers(cinemaOn: true, resolution: resolution) == .canAdd)
        #expect(DriveCinemaRules.offers(cinemaOn: true, resolution: DriveCinemaResolution(kind: .webDAV, sourceIDs: ["x"])) == .isInCinema)
        #expect(DriveCinemaRules.offers(cinemaOn: false, resolution: resolution) == nil)
        #expect(DriveCinemaRules.offers(cinemaOn: true, resolution: nil) == nil)
    }

    // MARK: The actions

    @MainActor private final class Recorder {
        var calls: [String] = []
        var shown: [(String, String)] = []
        var snapshot = DriveCinemaSnapshot()
        var fail: Error?
    }

    private func actions(_ log: Recorder, local: CinemaSource? = nil, stable: URL? = nil) -> DriveCinemaActions {
        let backend = DriveCinemaBackend(
            snapshot: { log.snapshot }, localSource: { _ in local }, stableURL: { _ in stable },
            addLocalFolder: { url in
                if let error = log.fail { throw error }
                log.calls.append("addLocalFolder " + url.lastPathComponent); return "src-local"
            },
            addRemoteFolder: { drive, kind, url, _, name in
                if let error = log.fail { throw error }
                log.calls.append("addRemoteFolder \(drive) \(kind.rawValue) \(name ?? "")"); return "src-remote"
            },
            addLocalFile: { url in
                if let error = log.fail { throw error }
                log.calls.append("addLocalFile " + url.lastPathComponent)
            },
            addRemoteFile: { drive, kind, entry in
                if let error = log.fail { throw error }
                log.calls.append("addRemoteFile \(drive) \(kind.rawValue) \(entry.name)")
            },
            scan: { log.calls.append("scan " + $0) },
            removeSource: { log.calls.append("removeSource " + $0) },
            removeEntry: { log.calls.append("removeEntry " + $0) },
            clearNotice: { log.calls.append("clearNotice") })
        return DriveCinemaActions(backend: backend, show: { log.shown.append(($0, $1)) })
    }

    @Test func addingAFolderAddsWithoutScanningThenStartsTheScanAndTellsThePerson() async {
        let log = Recorder()
        let local = CinemaSource(id: "x", kind: .localFolder, name: "Movies", path: "/fixture/Movies")
        await actions(log, local: local).add(.localFolder(URL(fileURLWithPath: "/fixture/Movies", isDirectory: true)))
        #expect(log.calls == ["addLocalFolder Movies", "scan src-local", "clearNotice"])
        #expect(log.shown.map(\.0) == [FL("已添加到影院")] && log.shown.map(\.1) == ["checkmark"])
    }

    @Test func addingADriveFolderAndVideosUsesTheKindOfTheDrive() async {
        let log = Recorder()
        log.snapshot = DriveCinemaSnapshot(connectable: drives)
        let folder = remoteEntry("Series", .folder), video = remoteEntry("a.mp4")
        let stable = URL(string: "https://dav.example.com/Movies/a.mp4")!
        let act = actions(log, stable: stable)
        await act.add(.remoteFolder(driveID: driveID, url: folder.url, itemID: nil, name: "Series"))
        await act.add(.remoteFile(driveID: driveID, entry: video))
        await act.add(.localFile(URL(fileURLWithPath: "/fixture/Movies/b.mp4")))
        #expect(log.calls == ["addRemoteFolder webdav-home webDAV Series", "scan src-remote", "clearNotice",
                              "addRemoteFile webdav-home webDAV a.mp4", "clearNotice", "addLocalFile b.mp4", "clearNotice"])
    }

    @Test func aFailedAddShowsTheErrorTextAndLeavesTheNoticeAlone() async {
        let log = Recorder()
        log.fail = CinemaError.sourceUnavailable
        await actions(log, local: CinemaSource(kind: .localFolder, name: "n", path: "/x")).add(.localFolder(URL(fileURLWithPath: "/x", isDirectory: true)))
        #expect(log.calls.isEmpty)
        #expect(log.shown.count == 1 && log.shown[0].0 == CinemaError.sourceUnavailable.localizedDescription && log.shown[0].1 == "exclamationmark.triangle")
    }

    @Test func removingTakesOutEverySourceOrEntryThatStandsForTheItem() async {
        let log = Recorder()
        let folder = CinemaSource(id: "s1", kind: .localFolder, name: "Movies", path: "/fixture/Movies")
        let url = URL(fileURLWithPath: "/fixture/Movies/a.mp4")
        log.snapshot = DriveCinemaSnapshot(sources: [folder], entries: [CinemaEntry(id: "e1", title: "a", stableURL: url), CinemaEntry(id: "e2", title: "a", stableURL: url)])
        let act = actions(log, local: folder)
        await act.remove(.localFolder(URL(fileURLWithPath: "/fixture/Movies", isDirectory: true)))
        #expect(log.calls == ["removeSource s1"])
        await act.remove(.localFile(url))
        #expect(log.calls == ["removeSource s1", "removeEntry e1", "removeEntry e2"])
        #expect(log.shown.map(\.0) == [FL("已从影院移除"), FL("已从影院移除")])
    }

    @Test func theConfirmationNamesTheItemAndSaysNothingOnDiskIsDeleted() {
        FlayerL10n.$override.withValue(.en) {
            #expect(DriveCinemaRules.removeTitle(name: "星环战记") == "Remove “星环战记” from Cinema?") // l10n-ignore
            #expect(DriveCinemaRules.removeMessage(isFolder: true).contains("not deleted"))
            #expect(DriveCinemaRules.removeMessage(isFolder: false).contains("not deleted"))
        }
        #expect(DriveCinemaRules.removeMessage(isFolder: true) != DriveCinemaRules.removeMessage(isFolder: false))
    }
}
