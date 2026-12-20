import Foundation
import Testing
@testable import Flayer

@MainActor @Suite(.serialized) struct FinalBackendCompositionTests {
    private let fm = FileManager.default
    private func folder(_ parent: URL, _ name: String) throws -> URL {
        let p = parent.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: p, withIntermediateDirectories: false)
        return p
    }

    @Test func catalogAndSmartListLoseAndRestoreTheSameIDAcrossTrashInNestedPlainFolder() async throws {
        let rig = try HomeLibraryRig(label: "final-catalog-organize-rules"); defer { rig.finish() }
        let lib = rig.library, root = try folder(rig.root, "Catalog"), nested = try folder(root,"Season")
        let file = nested.appendingPathComponent("Story.2025.mkv")
        try Data("synthetic directory entry".utf8).write(to: file)
        let wall = try lib.registerCatalogFolder(root, kind: .local)
        let plain = try #require(lib.addFolder(nested))
        #expect(await lib.scanFolder(wall) == .completed)
        let id = try #require(lib.item(for:file)?.id)
        let smart = try SmartPlaylistService(library:lib,scope:.local,current:{ .init(scope:.local,privacy:.standard) })
        let list = try smart.save(name:"Video",rule:.kind(.video))
        #expect(try lib.catalogPage().cards.map(\.id) == [id])
        #expect(try await smart.page(list.id).items.map(\.id) == [id])
        // If an explicit file operation accidentally rescans a plain nested folder,
        // this unindexed audio file would be imported even though only a video wall was selected.
        let audio = nested.appendingPathComponent("Untouched.mp3")
        try Data("unselected file".utf8).write(to:audio)
        let service = try lib.fileOrganizer(folderID:plain.id)
        let p = try await service.previewTrash([file.lastPathComponent])
        let token = try await service.confirmTrash(p.id)
        #expect(try await service.execute(token).phase == .applied)
        #expect(try lib.catalogPage().cards.isEmpty)
        #expect(try await smart.page(list.id).items.isEmpty)
        #expect(lib.item(for:audio) == nil)
        #expect(try await service.undo(p.id).phase == .undone)
        #expect(try lib.catalogPage().cards.map(\.id) == [id])
        #expect(try await smart.page(list.id).items.map(\.id) == [id])
        #expect(try await smart.playbackSource(in:list.id,for:id).url.standardizedFileURL == file.standardizedFileURL)
        #expect(lib.item(for:audio) == nil)
    }

    @Test func localOrganizerRejectsNewReadOnlyCatalogScopeWithoutDisablingItsLocalSibling() async throws {
        let rig = try HomeLibraryRig(label:"final-readonly-mount-policy"); defer { rig.finish() }
        let lib = rig.library, root = try folder(rig.root,"Root"), child = try folder(root,"Mounted")
        let local = try lib.registerCatalogFolder(root,kind:.local)
        let src = root.appendingPathComponent("Local.mkv"), remote = child.appendingPathComponent("Remote.mkv")
        try Data("local fixture".utf8).write(to:src); try Data("remote-labelled local fixture".utf8).write(to:remote)
        let service = try lib.fileOrganizer(folderID:local.id)
        let old = try await service.previewTrash(["Mounted/Remote.mkv"]), permit = try await service.confirmTrash(old.id)
        let readOnly = try lib.registerCatalogFolder(child,kind:.webDAV)
        #expect(throws:LocalFileOrganizer.Failure.unauthorized) { try lib.fileOrganizer(folderID:readOnly.id) }
        await #expect(throws:LocalFileOrganizer.Failure.unauthorized) { try await service.execute(permit) }
        await #expect(throws:LocalFileOrganizer.Failure.unauthorized) { try await service.previewMoves([.init(from:"Local.mkv",to:"Mounted/Local.mkv")]) }
        #expect(fm.fileExists(atPath:remote.path) && fm.fileExists(atPath:src.path))
        let okay = try await service.previewMoves([.init(from:"Local.mkv",to:"Renamed.mkv")])
        let token = try await service.confirmMoves(okay.id)
        #expect(try await service.execute(token).phase == .applied)
        _ = try await service.undo(okay.id)
        #expect(fm.fileExists(atPath:src.path))
    }

    @Test func videoVisibilityChangesWithoutRescanningOtherDirectoryContents() async throws {
        let rig = try HomeLibraryRig(label:"final-membership-kind"); defer { rig.finish() }
        let lib = rig.library, r = try folder(rig.root,"Catalog")
        let f = r.appendingPathComponent("Clip.mkv")
        try Data("test bytes".utf8).write(to:f)
        let wall = try lib.registerCatalogFolder(r,kind:.local)
        #expect(await lib.scanFolder(wall) == .completed)
        let id = try #require(lib.item(for:f)?.id)
        let db = try #require(lib.database)
        let oldScan = try db.query("SELECT last_scan FROM folders WHERE id=?", [.integer(wall.id)]).first?["last_scan"]?.doubleValue
        let rev = try CatalogOrganizerBridge.revision(db)
        let ignored = r.appendingPathComponent("Unselected.mkv")
        try Data("not selected for indexing".utf8).write(to:ignored)
        let service = try lib.fileOrganizer(folderID:wall.id)
        let preview = try await service.previewMoves([.init(from:"Clip.mkv",to:"Clip.mp3")])
        let ticket = try await service.confirmMoves(preview.id)
        _ = try await service.execute(ticket)
        #expect(try lib.catalogPage().cards.isEmpty)
        #expect(try CatalogOrganizerBridge.revision(db) != rev)
        _ = try await service.undo(preview.id)
        #expect(try lib.catalogPage().cards.map(\.id) == [id])
        #expect(lib.item(for:ignored) == nil)
        #expect(try db.query("SELECT last_scan FROM folders WHERE id=?", [.integer(wall.id)]).first?["last_scan"]?.doubleValue == oldScan)
    }

    @Test func crossInstanceFolderRegistrationIsAuthoritativeOverStalePresentationState() async throws {
        let rig = try HomeLibraryRig(label:"final-durable-source"); defer { rig.finish() }
        let lib = rig.library, other = MediaLibrary(databaseURL:lib.databaseURL); defer { other.close() }
        let root = try folder(rig.root,"Selected"), foreign = try folder(rig.root,"NotSelected")
        let clip = root.appendingPathComponent("Clip.mkv")
        try Data([1]).write(to:clip);try Data([2]).write(to:foreign.appendingPathComponent("Outside.mkv"))
        let saved = try #require(other.addFolder(root,recursive:false))
        #expect(!lib.folders.contains { $0.id == saved.id })
        var opened: [String] = []
        lib.metadataProbe = { source in
            opened.append(source.url.lastPathComponent)
            return (MediaMetadata(title:source.displayTitle,duration:0,container:"mkv"),nil,nil)
        }
        #expect(await lib.scanFolder(saved) == .completed)
        #expect(opened == ["Clip.mkv"])
        var forged=saved;forged.url=foreign
        #expect(await lib.scanFolder(forged) == .failed)
        _ = try other.registerCatalogFolder(root,kind:.local,recursive:true)
        #expect(await lib.scanFolder(saved) == .failed)
        let catalog = try #require(other.folders.first { $0.id == saved.id })
        #expect(await lib.scanFolder(catalog) == .completed)
        #expect(try lib.catalogPage().cards.count == 1 && opened == ["Clip.mkv"])
        other.removeFolder(id:saved.id)
        #expect(await lib.scanFolder(catalog) == .failed)
        #expect(opened == ["Clip.mkv"] && FileManager.default.fileExists(atPath:clip.path))
    }

    @Test func legacyParentPrunesSeparateWallAndNestedMountChildRemainsMetadataOnly() async throws {
        let rig=try HomeLibraryRig(label:"final-nested-scope");defer{rig.finish()}
        let lib=rig.library, outer=try folder(rig.root,"Root")
        let mount=try folder(outer,"Cloud"), peer=try folder(outer,"CloudExtra"), inner=try folder(mount,"Music")
        let local=peer.appendingPathComponent("Local.mkv"), remote=mount.appendingPathComponent("Remote.mkv")
        let audio=inner.appendingPathComponent("Track.mp3")
        for f in [local,remote,audio] { try Data([1]).write(to:f) }
        let normal=try #require(lib.addFolder(outer)), vault=try lib.registerCatalogFolder(mount,kind:.webDAV)
        let legacyChild=try #require(lib.addFolder(inner))
        var opened:[String]=[]
        lib.metadataProbe={s in opened.append(s.url.lastPathComponent);return (MediaMetadata(title:s.displayTitle,duration:6,container:"mkv"),1,0)}
        #expect(await lib.scanFolder(normal) == .completed)
        #expect(opened == ["Local.mkv"]); #expect(lib.item(for:remote)==nil); #expect(lib.item(for:audio)==nil)
        #expect(await lib.scanFolder(vault) == .completed)
        let id=try #require(lib.item(for:remote)?.id)
        #expect(try lib.catalogPage().cards.map(\.id) == [id])
        #expect(await lib.scanFolder(legacyChild) == .completed)
        #expect(lib.item(for:audio)?.folderID == legacyChild.id); #expect(opened == ["Local.mkv"])
    }

    @Test func registeringMountDuringPlainScanStopsBeforeAnotherPayloadOrStaleWrite() async throws {
        let rig=try HomeLibraryRig(label:"final-nested-changing");defer{rig.finish()}
        let lib=rig.library, other=MediaLibrary(databaseURL:lib.databaseURL);defer{other.close()}
        let outer=try folder(rig.root,"Root"), nested=try folder(outer,"Z-mount")
        let first=outer.appendingPathComponent("A.mkv"), second=nested.appendingPathComponent("B.mkv")
        try Data([3]).write(to:first);try Data([4]).write(to:second)
        let normal=try #require(lib.addFolder(outer))
        var opened:[String]=[], inserted=false
        lib.metadataProbe={s in
            opened.append(s.url.lastPathComponent)
            if !inserted { inserted=true;_ = try other.registerCatalogFolder(nested,kind:.quarkFS) }
            return (MediaMetadata(title:s.displayTitle,duration:3,container:"mkv"),1,0)
        }
        #expect(await lib.scanFolder(normal) == .failed)
        #expect(opened == ["A.mkv"]); #expect(lib.item(for:second)==nil); #expect(lib.item(for:first)==nil)
        #expect(await lib.scanFolder(normal) == .completed)
        #expect(opened == ["A.mkv","A.mkv"]); #expect(lib.item(for:first) != nil); #expect(lib.item(for:second)==nil)
    }

    @Test func missingTitlesFollowLanguageButNeverChangeFeedIdentityOrUserTitles() throws {
        // Only the fallback, not the feed publisher's own visible text, is localized.
        let url = URL(string:"https://feeds.invalid/catalog")!
        let input = Data(#"{"version":"https://jsonfeed.org/version/1.1","title":"Fixture","items":[{"id":"one","url":"https://feeds.invalid/one","content_text":""},{"id":"two","url":"https://feeds.invalid/two","title":"我的标题","content_text":""}]}"#.utf8)
        let zh = try FlayerL10n.$override.withValue(.zhHans) { try CreatorSourceAdapters.parse(input, at:url) }
        let en = try FlayerL10n.$override.withValue(.en) { try CreatorSourceAdapters.parse(input, at:url) }
        #expect(zh.map(\.id) == en.map(\.id))
        #expect(zh.map(\.title) == ["无标题","我的标题"])
        #expect(en.map(\.title) == ["Untitled","我的标题"])
    }

    @Test func staleSubtitleAttachmentCannotSuppressSeriesTrackRestoreForNewGeneration() async throws {
        let rig = try HomeLibraryRig(label:"final-subtitle-track-fence"); defer { rig.finish() }
        var conf = PlaybackCoordinatorConfiguration(softwareRendering:true,audioEnabled:false,persistHistory:true,playbackRangeStorageURL:nil)
        conf.rememberSeriesTracks = true
        let defaults = TemporaryDefaults.make()
        let p = PlaybackCoordinator(configuration:conf,playlist:.init(fileURL:rig.root.appendingPathComponent("q.json"),defaults:defaults),
                                    library:rig.library,commandDefaults:defaults,installsCommandRuntime:false)
        let f = rig.root.appendingPathComponent("selected.srt")
        try Data("1\n00:00:00,100 --> 00:00:01,000\nfixture\n".utf8).write(to:f)
        let generation = p.generation
        await #expect(throws:CancellationError.self) { try await p.addExternalTrack(f,kind:.subtitle,expectedGeneration:generation &+ 1) }
        #expect(p.generation == generation && !p.seriesManualKinds.contains(.subtitle))
        await p.shutdown()
    }
}
