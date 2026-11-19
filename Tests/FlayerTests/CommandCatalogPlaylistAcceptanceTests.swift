import AppKit
import Foundation
import ImageIO
import Testing
@testable import Flayer

@Suite("Complete original playlist command acceptance", .serialized)
@MainActor struct CommandCatalogPlaylistAcceptanceTests {
    private static let nativeEnabled=ProcessInfo.processInfo.environment["FLAYER_NATIVE_COMMAND_ACCEPTANCE"] == "1"

    @Test func everySortingLeafReadsActualOrderAndPreservesCurrentIdentity() async throws {
        let f=try QueueAcceptanceFixture();defer{f.close()}
        let expected:[String:[Int]]=["name":[2,0,1],"fileName":[1,2,0],"fileExtension":[1,0,2],"fileSize":[2,0,1],"duration":[1,2,0],"dateModified":[1,0,2],"folder":[1,2,0]]
        let records=f.records("playlistSort")
        #expect(records.count == 18)
        for record in records {
            f.reset();f.service.sort(by:.name,ascending:true)
            let parameter=try #require(record.action?.parameter)
            if parameter == "ascending" { f.service.sort(ascending:false) }
            try f.run(record)
            let indices=parameter == "ascending" ? [2,0,1] : parameter == "descending" ? [1,0,2] : expected[parameter]!
            #expect(f.store.items.map(\.id) == indices.map { f.items[$0].id },"\(record.id) actual order \(f.store.items.map(\.displayTitle))")
            #expect(f.store.currentItem?.id == f.items[1].id)
            #expect(f.runtime.state(of:.init(rawValue:record.id))?.isChecked == true)
            for other in records {
                let p=other.action!.parameter!
                let direction=["ascending","descending"].contains(p)
                let isDirection=["ascending","descending"].contains(parameter)
                if direction == isDirection && p != parameter { #expect(f.runtime.state(of:.init(rawValue:other.id))?.isChecked == false) }
            }
        }
        #expect(f.runtime.lastError == nil)
        f.assertSourcesUnmodified()
    }

    @Test func everyRemovalRepeatShuffleRandomizeAndFavoriteLeafReadsRealStores() async throws {
        let f=try QueueAcceptanceFixture();defer{f.close()}
        for action in ["playlistClear","playlistRemoveSelected","playlistRemoveUnselected","playlistRemoveMissing"] {
            for record in f.records(action) {
                f.reset()
                f.runtime.selectionProvider = { [f.items[1].id] }
                if action == "playlistRemoveMissing" {
                    f.store.add(contentsOf:[MediaSource(url:f.folder.appendingPathComponent("missing.mp4"))])
                    #expect(f.store.items.count == 4)
                }
                try f.run(record)
                let expected=action == "playlistClear" ? [] : action == "playlistRemoveSelected" ? [f.items[0].id,f.items[2].id] : action == "playlistRemoveUnselected" ? [f.items[1].id] : f.items.map(\.id)
                #expect(f.store.items.map(\.id) == expected,"\(record.id)")
                f.assertSourcesUnmodified()
            }
        }
        f.reset()
        for record in f.records("playlistRepeat") {
            f.store.repeatMode = .none
            try f.run(record)
            let expected=record.action!.parameter == "cycle" ? "all" : record.action!.parameter!
            #expect(f.store.repeatMode.rawValue == expected)
            for other in f.records("playlistRepeat") where other.action!.parameter != "cycle" {
                #expect(f.runtime.state(of:.init(rawValue:other.id))?.isChecked == (other.action!.parameter == expected))
            }
        }
        let shuffle=try #require(f.records("playlistShuffle").first)
        f.store.shuffleEnabled=false
        try f.run(shuffle);#expect(f.store.shuffleEnabled)
        #expect(f.runtime.state(of:.init(rawValue:shuffle.id))?.isChecked == true)
        try f.run(shuffle);#expect(!f.store.shuffleEnabled)
        f.store.flush()
        let restored=PlaylistStore(fileURL:f.store.storageURL,defaults:f.defaults)
        #expect(restored.repeatMode == f.store.repeatMode && restored.shuffleEnabled == f.store.shuffleEnabled)
        for record in f.records("playlistRandomize") {
            f.reset();var changed=false
            for _ in 0..<24 {
                try f.run(record)
                #expect(Set(f.store.items.map(\.id)) == Set(f.items.map(\.id)))
                #expect(f.store.items.count == 3 && f.store.currentItem?.id == f.items[1].id)
                if f.store.items.map(\.id) != f.items.map(\.id) { changed=true;break }
            }
            #expect(changed,"24 randomizations never produced a different permutation for \(record.id)")
        }
        f.reset()
        let favorite=try #require(f.records("playlistFavorite").first)
        try f.run(favorite);#expect(f.library.isFavorite(url:f.items[1].url))
        #expect(f.runtime.state(of:.init(rawValue:favorite.id))?.isChecked == true)
        let independent=MediaLibrary(databaseURL:f.folder.appendingPathComponent("library.sqlite"))
        #expect(independent.isFavorite(url:f.items[1].url));independent.close()
        try f.run(favorite);#expect(!f.library.isFavorite(url:f.items[1].url))
        #expect(f.runtime.state(of:.init(rawValue:favorite.id))?.isChecked == false)
        f.assertSourcesUnmodified();#expect(f.runtime.lastError == nil)
    }

    @Test(.enabled(if:nativeEnabled)) func nextPreviousSelectedAndReopenChangeActualLoadedSource() async throws {
        let f=try await MainCommandFixture.make()
        do {
            let second=f.folder.appendingPathComponent("03 second.mkv")
            try FileManager.default.copyItem(at:f.movie,to:second)
            try await f.c.open(.init(source:.files([f.movie,second]),autoplay:false,enginePreference:.mpv))
            #expect(f.c.playlist.items.count == 2)
            try f.runFirst("playlistNext");try await f.wait { !f.runtime.hasPendingCommands && f.c.originalSource?.url == second && f.c.model.phase == .playing }
            #expect(f.c.playlist.currentItem?.url == second)
            try f.runFirst("playlistPrevious");try await f.wait { !f.runtime.hasPendingCommands && f.c.originalSource?.url == f.movie && f.c.model.phase == .playing }
            #expect(f.c.playlist.currentItem?.url == f.movie)
            let selected=try #require(f.c.playlist.items.first { $0.url == second })
            f.runtime.selectionProvider={ [selected.id] }
            try f.runFirst("playlistPlaySelected");try await f.wait { !f.runtime.hasPendingCommands && f.c.originalSource?.url == second && f.c.model.phase == .playing }
            #expect(f.c.playlist.currentItem?.url == second)
            let generation=f.c.generation
            try f.runFirst("playlistReopen");try await f.wait { !f.runtime.hasPendingCommands && f.c.generation > generation && f.c.originalSource?.url == second && f.c.model.phase == .playing }
            #expect((await f.core.playbackSnapshot()).width == 320 && f.c.playlist.items.count == 2)
            f.c.pause();try await f.wait { f.c.model.phase == .paused }
            try await f.finish()
        } catch { await f.close();throw error }
    }

    @Test func autosaveLeavesRespectPrivateDefaultsPendingWritesAndFlush() async throws {
        let f=try QueueAcceptanceFixture();defer{f.close()}
        _=NSApplication.shared
        let c=PlaybackCoordinator(configuration:.init(softwareRendering:true,audioEnabled:false,persistHistory:true),playlist:f.store,library:f.library,commandDefaults:f.defaults)
        do {
            let runtime=try #require(c.commandRuntime)
            let records=f.catalog.records.filter { $0.action?.name == "system.playlist" && $0.action?.parameter == "autosave" }
            #expect(records.count == 2)
            for record in records {
                f.reset();f.store.autosaveEnabled=true;f.store.flush()
                let previous=try Data(contentsOf:f.store.storageURL)
                // Queue a write while autosave is still enabled, then turn it off.
                f.store.setTitle("Uncommitted title",for:[f.items[0].id])
                let id=FlayerCommandID(rawValue:record.id)
                #expect(runtime.state(of:id)?.isEnabled == true)
                #expect(runtime.perform(id));#expect(!f.store.autosaveEnabled)
                #expect(runtime.state(of:id)?.isChecked == false)
                try await Task.sleep(nanoseconds:500_000_000)
                f.store.flush()
                #expect(try Data(contentsOf:f.store.storageURL) == previous)
                #expect(PlaylistStore(fileURL:f.store.storageURL,defaults:f.defaults).autosaveEnabled == false)
                #expect(runtime.perform(id));#expect(f.store.autosaveEnabled)
                try await Task.sleep(nanoseconds:500_000_000)
                #expect(try Data(contentsOf:f.store.storageURL) != previous)
                let restored=PlaylistStore(fileURL:f.store.storageURL,defaults:f.defaults)
                #expect(restored.items.first { $0.id == f.items[0].id }?.title == "Uncommitted title")
                #expect(runtime.lastError == nil)
            }
            await c.shutdown()
        } catch { await c.shutdown();throw error }
    }

    @Test(.enabled(if:nativeEnabled)) func systemPlaylistQueueAlbumsCopyPasteDurationsAndThumbnailsReadRealResults() async throws {
        let clipboard=try MainClipboardBackup();defer{clipboard.restore()}
        let f=try await MainCommandFixture.make()
        do {
            let system=try #require(f.runtime.systemService)
            let second=f.folder.appendingPathComponent("03 queue copy.mkv")
            try FileManager.default.copyItem(at:f.movie,to:second)
            func records(_ parameter:String)->[CommandCatalog.Record] { f.records("system.playlist").filter { $0.action?.parameter == parameter } }
            func reset() { f.c.playlist.load(sources:[MediaSource(url:f.movie),MediaSource(url:second)]);f.c.playlist.setCurrent(f.c.playlist.items[0]);system.clearQueue() }
            for record in records("enqueue") {
                reset();let selected=f.c.playlist.items[1];f.runtime.selectionProvider={ [selected.id] }
                try f.run(record);#expect(system.queue == [selected.id])
                try f.run(record);#expect(system.queue == [selected.id],"Enqueue must not duplicate the same item")
                #expect(system.playbackFinished(queueFinished:false))
                try await f.wait { !f.runtime.hasPendingCommands && f.c.originalSource?.url == second && f.c.model.phase == .playing }
                #expect(system.queue.isEmpty && f.c.playlist.currentItem?.url == second)
                f.c.pause();try await f.wait { f.c.model.phase == .paused }
                try await f.c.open(.init(source:.url(f.movie),autoplay:false,enginePreference:.mpv))
            }
            for record in records("clearQueue") {
                reset();system.enqueue([f.c.playlist.items[1].id]);try f.run(record)
                #expect(system.queue.isEmpty && f.runtime.state(of:.init(rawValue:record.id))?.isEnabled == false)
            }
            let album=try f.library.savePlaylist(name:"Acceptance album",sources:[MediaSource(url:second),MediaSource(url:f.movie)])
            f.runtime.selectedAlbumProvider={album.id}
            for record in records("playAlbum") {
                reset();try f.run(record)
                try await f.wait { f.c.originalSource?.url == second && f.c.model.phase == .playing }
                #expect(f.c.playlist.items.map(\.url) == [second,f.movie])
                f.c.pause();try await f.wait { f.c.model.phase == .paused }
            }
            for record in records("copy") {
                reset();let selected=f.c.playlist.items[1];f.runtime.selectionProvider={ [selected.id] }
                try f.run(record)
                #expect(NSPasteboard.general.string(forType:.string) == second.path)
                let urls=(NSPasteboard.general.readObjects(forClasses:[NSURL.self]) as? [URL]) ?? []
                #expect(urls == [second])
            }
            for record in records("paste") {
                reset();NSPasteboard.general.clearContents();#expect(NSPasteboard.general.writeObjects([second as NSURL]))
                try f.run(record);#expect(f.c.playlist.items.map(\.url) == [f.movie,second,second])
            }
            reset();for item in f.c.playlist.items { f.c.playlist.setKnownDuration(nil,for:item) }
            for record in records("durations") {
                try f.run(record);try await f.wait { f.c.playlist.items.allSatisfy { (f.c.playlist.duration(for:$0) ?? 0) > 11.9 } }
                #expect(f.c.playlist.items.allSatisfy { (f.c.playlist.duration(for:$0) ?? 0) < 12.2 })
            }
            let selected=try #require(f.c.playlist.items.first { $0.url == second });f.runtime.selectionProvider={ [selected.id] }
            let existing=second.deletingPathExtension().appendingPathExtension("jpg")
            let defaultThumbnail=existing.deletingLastPathComponent().appendingPathComponent(second.deletingPathExtension().lastPathComponent+" 缩略图.jpg")
            let preserved=Data("Existing user thumbnail must not be overwritten".utf8);try preserved.write(to:defaultThumbnail)
            for record in records("thumbnails") {
                let output=defaultThumbnail.deletingLastPathComponent().appendingPathComponent(second.deletingPathExtension().lastPathComponent+" 缩略图 (2).jpg")
                try f.run(record);try await f.wait { !f.runtime.hasPendingCommands && FileManager.default.fileExists(atPath:output.path) }
                #expect(try Data(contentsOf:defaultThumbnail) == preserved)
                let source=try #require(CGImageSourceCreateWithURL(output as CFURL,nil)),image=try #require(CGImageSourceCreateImageAtIndex(source,0,nil))
                #expect(image.width == 1300 && image.height == 740)
                #expect((try FileManager.default.attributesOfItem(atPath:output.path)[.posixPermissions] as? NSNumber)?.intValue == 0o600)
                #expect((try FileManager.default.contentsOfDirectory(atPath:f.folder.path)).allSatisfy { !$0.hasPrefix(".Flayer-thumbnails-") })
                #expect(f.revealedURLs == [output],"Backend output-to-presentation handoff; this is not Finder GUI acceptance")
            }
            try await f.finish()
        } catch { await f.close();throw error }
    }

    @Test(.enabled(if:nativeEnabled)) func selectedTemporaryFileRenameAndTrashLeavesPreserveOtherFiles() async throws {
        let f=try await MainCommandFixture.make()
        do {
            let records=f.records("system.playlist")
            let bytes=Data([1,2,3,4])
            for record in records.filter({ $0.action?.parameter == "rename" }) {
                let name="rename-"+UUID().uuidString
                let old=f.folder.appendingPathComponent(name+".mkv"),new=f.folder.appendingPathComponent(name+" new.mkv")
                try bytes.write(to:old);let item=MediaSource(url:old);f.c.playlist.load(sources:[item]);f.runtime.selectionProvider={ [item.id] }
                f.runtime.inputHandler={ request in #expect(request.purpose == .renameFile);return .text(new.lastPathComponent) }
                try f.run(record);try await f.wait { FileManager.default.fileExists(atPath:new.path) && f.c.playlist.items.first?.url == new }
                let renamedBytes=try Data(contentsOf:new)
                #expect(!FileManager.default.fileExists(atPath:old.path) && renamedBytes == bytes)
            }
            for record in records.filter({ ["delete","deleteWithSubtitles"].contains($0.action?.parameter ?? "") }) {
                let stem="trash-"+UUID().uuidString
                let movie=f.folder.appendingPathComponent(stem+".mkv"),sidecar=f.folder.appendingPathComponent(stem+".en.srt"),unrelated=f.folder.appendingPathComponent(stem+"-other.srt")
                try bytes.write(to:movie);try Data("1\n00:00:00,000 --> 00:00:01,000\nTest\n".utf8).write(to:sidecar);try bytes.write(to:unrelated)
                let item=MediaSource(url:movie);f.c.playlist.load(sources:[item]);f.runtime.selectionProvider={ [item.id] }
                var notice="";f.runtime.messageHandler={notice=$0}
                let withSubtitles=record.action?.parameter == "deleteWithSubtitles"
                let prompt=withSubtitles ? "将 1 个文件及其同名字幕移到废纸篓？" : "将 1 个文件移到废纸篓？"
                f.runtime.inputHandler={ request in
                    #expect(request.purpose == .confirmAction);#expect(request.currentText == prompt);return .confirmation(true)
                }
                try f.run(record);try await f.wait { !FileManager.default.fileExists(atPath:movie.path) && f.c.playlist.items.isEmpty }
                #expect(FileManager.default.fileExists(atPath:sidecar.path) == !withSubtitles)
                #expect(try Data(contentsOf:unrelated) == bytes)
                #expect(notice == "已移到废纸篓：\(withSubtitles ? 2 : 1) 个文件")
            }
            try await f.finish()
        } catch { await f.close();throw error }
    }
}

@MainActor private final class QueueAcceptanceFixture {
    let folder:URL,store:PlaylistStore,library:MediaLibrary,controller:CatalogFixtureController,runtime:CommandCatalogRuntime,service:CommandPlaylistServices,catalog:CommandCatalog,defaults:UserDefaults,suite:String
    let items:[MediaSource],originals:[Data]
    init() throws {
        folder=FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-queue-acceptance-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        var sources:[MediaSource]=[]
        let data:[(String,String,String,Int,TimeInterval)]=[("z folder","zeta.mp4","Beta",3,20),("a folder","alpha.mkv","Gamma",5,10),("m folder","omega.webm","Alpha",1,30)]
        for (sub,file,title,size,modified) in data {
            let directory=folder.appendingPathComponent(sub);try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
            let path=directory.appendingPathComponent(file)
            try Data(repeating:UInt8(size),count:size).write(to:path)
            try FileManager.default.setAttributes([.modificationDate:Date(timeIntervalSince1970:modified)],ofItemAtPath:path.path)
            sources.append(MediaSource(url:path,title:title))
        }
        items=sources;originals=try sources.map { try Data(contentsOf:$0.url) }
        suite="flayer.system.tests.queue."+UUID().uuidString;defaults=try #require(UserDefaults(suiteName:suite))
        store=PlaylistStore(fileURL:folder.appendingPathComponent("playlist.json"),defaults:defaults);library=MediaLibrary(databaseURL:folder.appendingPathComponent("library.sqlite"))
        controller=CatalogFixtureController();catalog=try CommandCatalog();runtime=CommandCatalogRuntime(controller:controller,catalog:catalog)
        let current=sources[1]
        service=CommandPlaylistServices(playlist:store,library:library,currentSource:{current});runtime.playlistServices=service
        reset()
    }
    func reset() {
        store.load(sources:items);store.setCurrent(items[1]);service.sort(by:.name,ascending:true)
        store.load(sources:items);store.setCurrent(items[1]);store.repeatMode = .none
        for (item,time) in zip(items,[30.0,10,20]) { store.setKnownDuration(time,for:item) }
    }
    func records(_ action:String)->[CommandCatalog.Record] { catalog.records.filter { $0.action?.name == action } }
    func run(_ record:CommandCatalog.Record) throws {
        let id=FlayerCommandID(rawValue:record.id)
        if ProcessInfo.processInfo.environment["FLAYER_NATIVE_COMMAND_ACCEPTANCE"] == "1" {
            print("NATIVE_QUEUE_COMMAND id=\(record.id) action=\(record.action?.name ?? "unknown") parameter=\(record.action?.parameter ?? "none")")
        }
        #expect(runtime.state(of:id)?.isEnabled == true,"Disabled \(record.id)")
        #expect(runtime.perform(id));#expect(runtime.lastError == nil,"\(record.id) \(runtime.lastError?.message ?? "")")
    }
    func assertSourcesUnmodified() { for (index,item) in items.enumerated() { #expect((try? Data(contentsOf:item.url)) == originals[index]) } }
    func close() { runtime.shutdown();store.flush();library.close();defaults.removePersistentDomain(forName:suite);try? FileManager.default.removeItem(at:folder) }
}
