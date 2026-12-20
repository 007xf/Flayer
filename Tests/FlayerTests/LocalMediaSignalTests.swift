import Foundation
import Testing
@testable import Flayer

@Suite("Local media signal backend") struct LocalMediaSignalTests {
    private func folder() throws -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-signals-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return u
    }
    private let starts = [42, 83, 131, 167, 214, 275, 338, 395, 471, 525, 586, 632, 675, 734, 789, 843]
    private func cues(_ starts: [Int]) -> [Range<Int>] {
        starts.enumerated().map { i, t in t..<(t + [12,24,19,16,27,13,21][i%7]) }
    }
    private func format(_ t: Int) -> String { String(format: "%02d:%02d:%02d,%03d", t/36000,t/600%60,t/10%60,t%10*100) }
    private func subtitle(_ c: [Range<Int>]) -> Data {
        let blocks = c.enumerated().map { i,x in "\(i+1)\r\n\(format(x.lowerBound)) --> \(format(x.upperBound))\r\n<i>line \(i)</i>\r\n" }
        return Data(("\u{FEFF}"+blocks.joined(separator:"\r\n")+"\r\n").utf8)
    }
    private func wav(_ tones: [Int], _ file: URL) throws {
        // Only synthetic voiced-like tone bursts, never real recordings. One frequency per 100 ms.
        var cache = [Int:[Int16]](), samples = [Int16](); samples.reserveCapacity(tones.count*400)
        for f in tones {
            if cache[f] == nil {
                cache[f] = (0..<400).map { n in
                    let phase = 2 * Double.pi * Double(n) * Double(f) / 4000
                    return f == 0 ? 0 : Int16(6500*sin(phase)+900*sin(2*phase))
                }
            }
            samples.append(contentsOf: cache[f]!)
        }
        var d = Data("RIFF".utf8)
        func le<T: FixedWidthInteger>(_ value: T) { var n = value.littleEndian; withUnsafeBytes(of: &n) { d.append(contentsOf:$0) } }
        le(UInt32(36+samples.count*2)); d.append(Data("WAVEfmt ".utf8)); le(UInt32(16)); le(UInt16(1)); le(UInt16(1))
        le(UInt32(4000)); le(UInt32(8000)); le(UInt16(2)); le(UInt16(16)); d.append(Data("data".utf8)); le(UInt32(samples.count*2))
        samples.withUnsafeBytes { d.append(contentsOf:$0) }
        try d.write(to:file)
    }
    @Test func realDecoderPositiveAndNegativeOffsetConfirmCopyAndStalePreview() async throws {
        let dir = try folder(); defer { try? FileManager.default.removeItem(at:dir) }
        let srt = dir.appendingPathComponent("source.srt"), dest = dir.appendingPathComponent("aligned.srt")
        let ranges = cues(starts), original = subtitle(ranges)
        try original.write(to:srt)
        for shift in [32,-17,0] {
            let file = dir.appendingPathComponent("voice-\(shift).wav")
            let notes = (0..<920).map { t in ranges.contains(where: { $0.contains(t-shift) }) ? 220+(t%7)*41 : 0 }
            try wav(notes,file)
            let preview = try await LocalSubtitleSync.preview(media:file,srt:srt)
            #expect(abs(preview.offsetSeconds-Double(shift)/10) <= 0.11)
            #expect(preview.correlation > 0.90 && preview.supportingRegions >= 2)
            #expect(preview.examples.count == 3 && preview.examples.first?.text == "line 0")
            if shift == 32 {
                try LocalSubtitleSync.confirm(preview,to:dest)
                let expected = try SubtitleTimingEditor.adjust(String(decoding:original,as:UTF8.self),format:.srt,using:.init(offset:3.2))
                #expect(try Data(contentsOf:dest) == Data(expected.utf8))
                #expect(throws:(any Error).self) { try LocalSubtitleSync.confirm(preview,to:dest) }
                #expect(throws:LocalSignalError.confirmNewSRT) { try LocalSubtitleSync.confirm(preview,to:srt) }
                #expect(try Data(contentsOf:srt) == original)
            }
            if shift == 0 {
                var revised = original; revised.append(contentsOf:[13,10]); try revised.write(to:srt)
                let later = dir.appendingPathComponent("should-not-exist.srt")
                #expect(throws:LocalSignalError.sourceChanged) { try LocalSubtitleSync.confirm(preview,to:later) }
                #expect(!FileManager.default.fileExists(atPath:later.path))
            }
        }
    }
    @Test func rejectsContinuousSparsePeriodicOrInconsistentActivity() throws {
        let ranges = cues(starts)
        func window(_ speech: (Int)->Bool) -> SignalWindow {
            .init(startTick:0,frames:(0..<900).map { .init(db:speech($0) ? -16 : -100,zcr:0.15,lag3:0.2,lag7:0.1) })
        }
        func estimate(_ c: [Range<Int>], _ w: SignalWindow) throws -> LocalSubtitleSync.Estimate {
            try LocalSubtitleSync.correlate(c.map { Double($0.lowerBound)/10..<Double($0.upperBound)/10 },[w],duration:900)
        }
        #expect(throws:LocalSignalError.insufficientSpeech) { try estimate(ranges,window { _ in false }) }
        #expect(throws:LocalSignalError.insufficientSpeech) { try estimate(ranges,window { _ in true }) }
        #expect(throws:LocalSignalError.insufficientSpeech) { try estimate(Array(ranges.prefix(3)),window { $0%20<10 }) }
        let periodic = stride(from:10,to:890,by:40).map { $0..<($0+17) }
        #expect(throws:LocalSignalError.ambiguousAlignment) { try estimate(periodic,window { (0..<17).contains(($0-10+4000)%40) }) }
        #expect(throws:LocalSignalError.ambiguousAlignment) {
            try estimate(ranges,window { t in ranges.contains(where:{ $0.contains(t - (t < 450 ? 24 : -31)) }) })
        }
    }
    @Test func rejectsNetworkAndUnsupportedPlaylistBeforeFollowingAnything() async throws {
        let dir = try folder(); defer { try? FileManager.default.removeItem(at:dir) }
        let srt = dir.appendingPathComponent("input.srt"); try subtitle(cues(starts)).write(to:srt)
        let net = try #require(URL(string:"https://example.invalid/video.mkv"))
        await #expect(throws:LocalSignalError.localFileRequired) { try await LocalSubtitleSync.preview(media:net,srt:srt) }
        let play = dir.appendingPathComponent("misnamed.wav")
        try Data("#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXTINF:2,\nhttps://example.invalid/segment.ts\n#EXT-X-ENDLIST\n".utf8).write(to:play)
        await #expect(throws:LocalSignalError.unsupportedMedia) { try await LocalSubtitleSync.preview(media:play,srt:srt) }
        let link = dir.appendingPathComponent("alias.wav"); try FileManager.default.createSymbolicLink(at:link,withDestinationURL:play)
        await #expect(throws:LocalSignalError.localFileRequired) { try await LocalSubtitleSync.preview(media:link,srt:srt) }
        let bad = dir.appendingPathComponent("bad.srt"); var malformed = subtitle(cues(starts)); malformed.append(Data("1x --> 1y\ntext\n".utf8)); try malformed.write(to:bad)
        await #expect(throws:LocalSignalError.invalidSubtitle) { try await LocalSubtitleSync.preview(media:net,srt:bad) }
    }

    private func note(_ seed: UInt32, _ slot: Int) -> Int {
        var x = seed &+ UInt32(slot) &* 0x9e3779b9
        x = (x ^ (x >> 16)) &* 0x85ebca6b; x = (x ^ (x >> 13)) &* 0xc2b2ae35; x ^= x >> 16
        return 120 + Int(x%100)*11
    }
    private func ep(_ id: Int, _ dir: URL, different: Bool = false) throws -> LocalEpisodePatterns.Episode {
        let u = dir.appendingPathComponent("ep\(id)-\(different).wav"), padding = [0,20,50,0][id]
        let op = 40+padding, ed = 1580+padding
        let notes = (0..<2000).map { t in
            if !different && (op..<(op+270)).contains(t) { return note(937,(t-op)/5) }
            if !different && (ed..<(ed+270)).contains(t) { return note(7501,(t-ed)/5) }
            return note(300 + UInt32(id)*11,t/5)
        }
        try wav(notes,u)
        return .init(episodeID:"ep\(id)",seriesID:"series",editionID:"cut-language",file:u,hasChapters:false)
    }
    @Test func threeLocalFilesFindOnlyFiniteRepeatedRegionsAndLeavePostCreditStory() async throws {
        let dir = try folder(); defer { try? FileManager.default.removeItem(at:dir) }
        let episodes = try [0,1,2].map { try ep($0,dir) }
        let out = try await LocalEpisodePatterns.suggest(episodes)
        let head = try #require(out.first(where:{ $0.region == .nearBeginning }))
        let tail = try #require(out.first(where:{ $0.region == .nearEnd }))
        #expect(out.count == 2 && head.agreement >= 0.90 && tail.agreement >= 0.90)
        for i in 0..<3 {
            let d = Double([0,2,5][i])
            let a = try #require(head.intervals["ep\(i)"]), b = try #require(tail.intervals["ep\(i)"])
            #expect(a.start >= 4+d && a.start <= 5.2+d && a.end >= 29.5+d && a.end <= 31+d)
            #expect(b.start >= 158+d && b.start <= 159.2+d && b.end >= 183.5+d && b.end <= 185+d)
            #expect(b.end < 191) // the scene after the credits is preserved, not extended to the 200s EOF
        }
        let other = try ep(3,dir,different:true)
        #expect(try await LocalEpisodePatterns.suggest([episodes[0],episodes[1],other]).isEmpty)
        let hard = dir.appendingPathComponent("same-file.wav")
        try FileManager.default.linkItem(at:episodes[0].file,to:hard)
        let duplicate = LocalEpisodePatterns.Episode(episodeID:"new-name",seriesID:"series",editionID:"cut-language",file:hard,hasChapters:false)
        await #expect(throws:LocalSignalError.invalidEpisodeGroup) { try await LocalEpisodePatterns.suggest([episodes[0],duplicate,episodes[1]]) }
    }
    @Test func rejectsMismatchedCutsChaptersAndPrecancelledWork() async throws {
        let u = URL(fileURLWithPath:"/nonexistent-signal-fixture.wav")
        func e(_ id:String, _ edition:String = "cut", _ chapters: Bool = false) -> LocalEpisodePatterns.Episode {
            .init(episodeID:id,seriesID:"s",editionID:edition,file:u,hasChapters:chapters)
        }
        for episodes in [[e("1"),e("2")],[e("1"),e("2"),e("3","remaster")],[e("1"),e("2"),e("3","cut",true)]] {
            await #expect(throws:LocalSignalError.invalidEpisodeGroup) { try await LocalEpisodePatterns.suggest(episodes) }
        }
        let cancel = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try await LocalSubtitleSync.preview(media:u,srt:u)
        }
        await #expect(throws:CancellationError.self) { try await cancel.value }
    }

    @Test func CLIRequiresExactPreviewTokenAndNewOutput() async throws {
        let dir = try folder(); defer { try? FileManager.default.removeItem(at:dir) }
        let srt = dir.appendingPathComponent("source.srt"), media = dir.appendingPathComponent("tone.wav")
        let destination = dir.appendingPathComponent("fresh.srt"), c = cues(starts)
        try subtitle(c).write(to:srt)
        try wav((0..<920).map { t in c.contains(where:{ $0.contains(t-22) }) ? 340 : 0 },media)
        let opts = ["input":media.path,"subtitle":srt.path]
        let p = try await LocalSignalCommand.run("subtitle-sync",opts)
        let token = try #require(p["approvalID"] as? String)
        #expect(token.count == 64 && p["exported"] as? Bool == false)
        #expect(!FileManager.default.fileExists(atPath:destination.path))
        var bad = opts; bad["out"] = destination.path; bad["confirm"] = "stale"
        await #expect(throws:LocalSignalError.sourceChanged) { try await LocalSignalCommand.run("subtitle-sync",bad) }
        #expect(!FileManager.default.fileExists(atPath:destination.path))
        bad["confirm"] = token
        let result = try await LocalSignalCommand.run("subtitle-sync",bad)
        #expect(result["exported"] as? Bool == true)
        #expect(FileManager.default.fileExists(atPath:destination.path))
        await #expect(throws:(any Error).self) { try await LocalSignalCommand.run("subtitle-sync",bad) }
        #expect(await BackendCLI.run(["backend","subtitle-sync","--input","https://example.invalid/not-a-file","--subtitle",srt.path]) == 1)
        #expect(await BackendCLI.run(["backend","episode-patterns","--series","test","--edition","cut"]) == 1)
        #expect(BackendCLI.help.contains("subtitle-sync") && BackendCLI.help.contains("episode-patterns"))
    }

    @Test func actualContainerChaptersVetoEvenIfCallerSaysChapterless() async throws {
        let dir = try folder(); defer { try? FileManager.default.removeItem(at:dir) }
        let media = dir.appendingPathComponent("input.wav"), tagged = dir.appendingPathComponent("tagged.mka")
        let metadata = dir.appendingPathComponent("meta.txt")
        try wav(Array(repeating: 240,count:30),media)
        try Data(";FFMETADATA1\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=0\nEND=3000\ntitle=Test\n".utf8).write(to:metadata)
        let decoder = try LocalSignalDecoder()
        let proc = try await BackendProcess.run(executable:decoder.ffmpeg,
            arguments:["-nostdin","-hide_banner","-v","error","-protocol_whitelist","file","-i",media.path,
                       "-protocol_whitelist","file","-f","ffmetadata","-i",metadata.path,"-map","0:a","-map_chapters","1",
                       "-c:a","copy","-f","matroska",tagged.path], timeout:10,killProcessGroup:true,environment:["LC_ALL":"C"])
        #expect(proc.status == 0)
        let asset = try await decoder.inspect(tagged,audioOrdinal:0)
        #expect(asset.hasChapters)
        let es = (1...3).map { LocalEpisodePatterns.Episode(episodeID:"\($0)",seriesID:"s",editionID:"c",file:tagged,hasChapters:false) }
        await #expect(throws:LocalSignalError.invalidEpisodeGroup) { try await LocalEpisodePatterns.suggest(es) }
    }

    @Test func silenceConstantRepriseAndIdenticalCopiesAreNotCreditEvidence() throws {
        func band(seed:UInt32,mode:Int) -> LocalEpisodePatterns.Band {
            let frames: [SignalFrame] = (0..<1600).map { tick in
                if mode == 0 { return .init(db:-100,zcr:0,lag3:0,lag7:0) }
                if mode == 1 { return .init(db:-20,zcr:0.10,lag3:0.30,lag7:0.20) }
                let part = tick/5
                let shared = (18..<74).contains(part) || (190..<246).contains(part)
                let slot = shared ? ((part<100 ? part-18 : part-190)) : part
                let s = mode == 3 ? UInt32(1) : shared ? 992 : seed
                let a = Float(note(s,slot))/1300, b = Float(note(s &+ 317,slot))/1300, c = Float(note(s &+ 74,slot))/1300
                return .init(db:-22,zcr:a*0.5,lag3:b*2-1,lag7:c*2-1)
            }
            return .init(window:.init(startTick:0,frames:frames),duration:8000)
        }
        for mode in 0...3 {
            let bands = [11,22,33].map { band(seed:UInt32($0),mode:mode) }
            #expect(try LocalEpisodePatterns.common(bands:bands,ids:["a","b","c"],region:.nearBeginning) == nil)
        }
    }
}
