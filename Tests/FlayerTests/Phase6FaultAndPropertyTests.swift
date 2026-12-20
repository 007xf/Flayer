import Foundation
import Testing
@testable import Flayer

private struct P6Random {
    let seed: UInt64
    private var state: UInt64

    init() throws {
        let seed: UInt64
        if let raw = ProcessInfo.processInfo.environment["FLAYER_PROP_SEED"] {
            let hex = raw.lowercased().hasPrefix("0x")
            seed = try #require(UInt64(hex ? String(raw.dropFirst(2)) : raw, radix: hex ? 16 : 10),
                                "Invalid FLAYER_PROP_SEED: \(raw.debugDescription)")
        } else {
            seed = 0xF1A6_0806
        }
        self.seed = seed
        state = seed
    }

    mutating func value(_ limit: Int) -> Int {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Int((state >> 32) % UInt64(limit))
    }
}

// Single consumer; the deadline reports stalled work, never determines the order of admission.
@MainActor private final class P6Signal {
    private var signaled = false
    private var waiter: CheckedContinuation<Bool, Never>?

    func signal() {
        signaled = true
        let pending = waiter
        waiter = nil
        pending?.resume(returning: true)
    }

    func wait(until deadline: DispatchTime) async -> Bool {
        if signaled { return true }
        guard DispatchTime.now() < deadline else { return false }
        return await withCheckedContinuation { continuation in
            waiter = continuation
            DispatchQueue.main.asyncAfter(deadline: deadline) { [weak self] in
                guard let self, let pending = self.waiter else { return }
                self.waiter = nil
                pending.resume(returning: false)
            }
        }
    }
}

@Suite("Phase 6: fault and property regressions")
struct Phase6FaultAndPropertyTests {
    @Test func generatedMediaNamesHaveStableParseAndNormalization() throws {
        var rng = try P6Random()
        let invented = ["Nirel", "朔澜", "岚汀", "ユノラ", "Ne\u{301}ra", "Ｒｉｎａ", "별누리", "Oré", "Lo🪁"]
        for i in 0..<640 {
            let title = invented[rng.value(invented.count)] + " " + invented[rng.value(invented.count)]
            let season = 1 + rng.value(8), episode = 1 + rng.value(48)
            let name: String
            switch i % 8 {
            case 0: name = "Nirel S\(season)E\(episode).mkv"
            case 1: name = "\(title)（\(1990 + rng.value(34))）.mp4"
            case 2: name = "[雾舟] \(title) [\(episode)] [720p].mkv"
            case 3: name = "\(title)\t 测试\n\(episode).mkv"
            case 4: name = "\(title)\u{0001} \(episode).mov"
            case 5: name = "\(title)【第\(episode)集】.mp4"
            case 6: name = "\(title)　 (短篇) \(episode).mkv"
            default: name = String(repeating: "Nira ", count: 55 + rng.value(30)) + title + ".mkv"
            }
            let why = "FLAYER_PROP_SEED=\(rng.seed) case=\(i) name=\(name.debugDescription)"
            let result = MediaTitleParser.parse(name: name, maxYear: 2030)
            #expect(MediaTitleParser.parse(path: name, maxYear: 2030) == result, "\(why)")
            let folded = MediaTitleParser.collapsedWidthFoldedName(name)
            #expect(MediaTitleParser.collapsedWidthFoldedName(folded) == folded, "\(why)")
            let key = MediaTitleParser.titleKey(title: result.title, year: nil)
            #expect(MediaTitleParser.titleKey(title: result.title.precomposedStringWithCanonicalMapping,
                                             year: nil) == key, "\(why)")
            let withYear = result.year.map { key + "|" + String($0) } ?? key
            #expect(result.titleKey == (key.isEmpty ? "" : withYear), "\(why)")
            if i % 8 == 0 {
                #expect(result.title == "Nirel" && result.season == season && result.episode == episode, "\(why)")
            }
        }
    }

    private func source(_ i: Int, padding: Int = 0) throws -> VodSource {
        let id = try #require(UUID(uuidString: String(format: "00000000-0000-4000-8000-%012d", i + 1)))
        let label = "虚构片库 \(i)"
        let path = "x" + String(repeating: "a", count: padding)
        var item = try VodSource(id: id, name: label, address: "https://p6-\(i).example.invalid/\(path)",
                                 enabled: i % 3 != 0)
        item.adult = i % 4 == 0
        return item
    }

    @Test func sourceCountLimitsAndRoundTripKeepOrderedPortableFields() throws {
        let items = try (0...256).map { try source($0) }
        for n in [0, 1, 256] {
            let subset = Array(items.prefix(n))
            let data = try VodTVBoxImport.export(subset)
            let report = try VodTVBoxImport.parse(data)
            #expect(report.skipped.isEmpty && report.accepted.count == n, "count=\(n)")
            #expect(report.accepted.map(\.name) == subset.map(\.name), "count=\(n)")
            #expect(report.accepted.map(\.apiEndpointURL) == subset.map(\.apiEndpointURL), "count=\(n)")
            #expect(report.accepted.map(\.enabled) == subset.map(\.enabled), "count=\(n)")
            #expect(report.accepted.map(\.adult) == subset.map(\.adult), "count=\(n)")
            // Imports generate fresh local IDs. Compare portable fields, not identity or raw JSON bytes.
        }
        #expect(throws: VodSupplyError.tooManySources) { _ = try VodTVBoxImport.export(items) }
        let rows = items.map { ["name": $0.name, "type": "1", "api": $0.apiEndpointURL.absoluteString] }
        let tooMany = try JSONSerialization.data(withJSONObject: ["sites": rows])
        #expect(throws: VodSupplyError.tooManySources) { _ = try VodTVBoxImport.parse(tooMany) }
    }

    @Test func exportAndImportAtOneMiBAndOneByteEitherSide() throws {
        let count = 256, cap = 1_048_576
        let short = try (0..<count).map { try source($0) }
        let baseline = try VodTVBoxImport.export(short).count
        try #require(baseline < cap - 1)
        for size in [cap - 1, cap, cap + 1] {
            // Only ASCII path characters vary. Divide the measured gap over 256 unique sites so no
            // endpoint bumps into its own 4096-byte field limit before the document boundary.
            let extra = size - baseline
            let items = try (0..<count).map { i in
                try source(i, padding: extra / count + (i < extra % count ? 1 : 0))
            }
            try #require(items.allSatisfy { $0.apiEndpointURL.absoluteString.utf8.count <= 4096 }, "bytes=\(size)")
            if size > cap {
                #expect(throws: VodSupplyError.tooLarge) { _ = try VodTVBoxImport.export(items) }
            } else {
                let data = try VodTVBoxImport.export(items)
                #expect(data.count == size, "bytes=\(size)")
                let report = try VodTVBoxImport.parse(data)
                #expect(report.accepted.count == count && report.skipped.isEmpty, "bytes=\(size)")
            }
            var padded = Data("{\"sites\":[]}".utf8)
            padded.append(Data(repeating: 0x20, count: size - padded.count))
            if size > cap {
                #expect(throws: VodSupplyError.tooLarge) { _ = try VodTVBoxImport.parse(padded) }
            } else {
                let report = try VodTVBoxImport.parse(padded)
                #expect(report.accepted.isEmpty && report.skipped.isEmpty, "bytes=\(size)")
            }
        }
    }

    @Test func sourceDocumentsDistinguishMalformedRootFromSkippedRows() throws {
        for s in ["", "{", "[]", "{}", "{\"sites\":true}", "{\"sites\":[}"] {
            #expect(throws: VodSupplyError.invalidConfig, "input=\(s.debugDescription)") {
                _ = try VodTVBoxImport.parse(Data(s.utf8))
            }
        }
        let json = #"{"sites":[null,{},{"type":0,"api":"unused"},{"type":99,"api":"unused"}]}"#
        let report = try VodTVBoxImport.parse(Data(json.utf8))
        #expect(report.accepted.isEmpty)
        #expect(report.skipped.map(\.reason) == [.malformed, .malformed, .xmlNotSupported, .unsupportedProtocol])
        #expect(report.skipped.map(\.index) == [0, 1, 2, 3])
    }

    @MainActor @Test func invalidPreferenceFilesDefaultOnOpenButRejectImportsWithoutMutation() throws {
        let root = try ArtworkTestSupport.scratchFolder("p6-pref-invalid")
        defer { try? FileManager.default.removeItem(at: root) }
        let bad = root.appendingPathComponent("candidate.json"), valid = root.appendingPathComponent("settings.json")
        let tokens = MemoryMediaServerTokenStore()
        let live = FlayerPreferencesStore(fileURL: valid, mediaServerTokens: tokens)
        live.value.reopenLastOnLaunch = true
        let original = live.value, originalBytes = try Data(contentsOf: valid)
        let fixtures: [(String, Data)] = [
            ("truncated", Data("{\"resumePlayback\":".utf8)),
            ("invalid UTF-8", Data([0x7B, 0x22, 0x61, 0x22, 0x3A, 0xFF, 0x7D])),
            ("wrong root", Data("[]".utf8))
        ]
        for (label, bytes) in fixtures {
            try bytes.write(to: bad)
            let cold = FlayerPreferencesStore(fileURL: bad, mediaServerTokens: tokens)
            #expect(cold.value.resumePlayback && !cold.value.reopenLastOnLaunch, "\(label)")
            #expect(try Data(contentsOf: bad) == bytes, "\(label)")
            #expect(throws: (any Error).self, "\(label)") { try live.importFile(bad) }
            #expect(live.value == original, "\(label)")
            #expect(try Data(contentsOf: valid) == originalBytes, "\(label)")
        }
    }

    @MainActor @Test func preferencesDecodePerFieldAndNormalizeIdempotently() throws {
        let root = try ArtworkTestSupport.scratchFolder("p6-pref-decode")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("prefs.json")
        let json = #"{"resumePlayback":["wrong"],"reopenLastOnLaunch":true,"rememberedLinkHosts":["B.invalid","a.invalid","","b.INVALID"]}"#
        try Data(json.utf8).write(to: file)
        let store = FlayerPreferencesStore(fileURL: file, mediaServerTokens: MemoryMediaServerTokenStore())
        #expect(store.value.resumePlayback && store.value.reopenLastOnLaunch)
        #expect(store.value.rememberedLinkHosts == ["a.invalid", "b.invalid"])
        var next = store.value
        next.reopenLastOnLaunch = false
        try store.commitVodSupply(next)
        let bytes = try Data(contentsOf: file)
        try store.commitVodSupply(next)
        #expect(try Data(contentsOf: file) == bytes)
        let again = FlayerPreferencesStore(fileURL: file, mediaServerTokens: MemoryMediaServerTokenStore())
        #expect(again.value.rememberedLinkHosts == next.rememberedLinkHosts)
        #expect(again.value.resumePlayback && !again.value.reopenLastOnLaunch)
    }

    @MainActor @Test func failedTransactionalPreferenceWritePreservesStoreAndLastDurableFile() throws {
        let root = try ArtworkTestSupport.scratchFolder("p6-pref-commit")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("prefs.json"), saved = root.appendingPathComponent("saved.json")
        let store = FlayerPreferencesStore(fileURL: file, mediaServerTokens: MemoryMediaServerTokenStore())
        var prior = store.value
        prior.reopenLastOnLaunch = true
        try store.commitVodSupply(prior)
        let snapshot = try Data(contentsOf: file)
        // A directory at the intended file path makes replacement fail for every permissions model.
        try FileManager.default.moveItem(at: file, to: saved)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        let marker = file.appendingPathComponent("marker")
        try Data([7]).write(to: marker)
        var next = prior
        next.reopenLastOnLaunch = false
        #expect(throws: VodSupplyError.storage) { try store.commitVodSupply(next) }
        #expect(store.value == prior)
        #expect(try Data(contentsOf: marker) == Data([7]))
        #expect(try Data(contentsOf: saved) == snapshot)
        let reopened = FlayerPreferencesStore(fileURL: saved, mediaServerTokens: MemoryMediaServerTokenStore())
        #expect(reopened.value.reopenLastOnLaunch)
        let entries = try FileManager.default.contentsOfDirectory(atPath: root.path).sorted()
        #expect(entries == ["prefs.json", "saved.json"])
    }

    private enum Outcome: Int { case returned, cancelled, threw }
    private enum GateFault: Error { case fixture }

    @MainActor @Test func queuedWorkFinishesInFIFOOrderIncludingCancellationAndThrows() async throws {
        var rng = try P6Random()
        let seed = rng.seed, count = 128
        // A seeded rotation within each group preserves guaranteed coverage of all three exits.
        var expected: [Outcome] = []
        for _ in 0..<(count / 4) {
            let rotate = rng.value(4), choices: [Outcome] = [.cancelled, .threw, .returned, .returned]
            expected += (0..<4).map { choices[($0 + rotate) % 4] }
        }
        let gate = SerialGate(), held = P6Signal(), release = P6Signal(), drained = P6Signal()
        let deadline = DispatchTime.now() + .seconds(30)
        var workers: [Task<Void, Never>] = []
        var active = 0, highWater = 0
        var entered: [Int] = [], observed: [Int: Outcome] = [:], completions = 0
        let holder = Task { @MainActor in
            await gate.run {
                active += 1
                defer { active -= 1 }
                held.signal()
                let released = await release.wait(until: deadline)
                #expect(released, "holder not released: FLAYER_PROP_SEED=\(seed)")
            }
        }
        defer {
            release.signal()
            holder.cancel()
            for task in workers { task.cancel() }
        }
        let acquired = await held.wait(until: deadline)
        try #require(acquired, "holder did not enter: FLAYER_PROP_SEED=\(seed)")
        for id in 0..<count {
            let atGate = P6Signal(), action = expected[id]
            let worker = Task { @MainActor in
                let outcome: Outcome
                // Signal and call run from the same actor turn. The observer can admit the next
                // worker only after this one has yielded in the held gate (no scheduler guesses).
                atGate.signal()
                do {
                    try await gate.run {
                        entered.append(id)
                        active += 1
                        highWater = max(highWater, active)
                        defer { active -= 1 }
                        try Task.checkCancellation()
                        await Task.yield()  // exercise exclusion across a suspension, not admission order
                        if action == .threw { throw GateFault.fixture }
                    }
                    outcome = .returned
                } catch is CancellationError {
                    outcome = .cancelled
                } catch GateFault.fixture {
                    outcome = .threw
                } catch {
                    Issue.record("FLAYER_PROP_SEED=\(seed) worker=\(id) unexpected error: \(error)")
                    outcome = .threw
                }
                observed[id] = outcome
                completions += 1
                if completions == count { drained.signal() }
            }
            workers.append(worker)
            let arrived = await atGate.wait(until: deadline)
            try #require(arrived, "FLAYER_PROP_SEED=\(seed) worker=\(id) did not reach gate")
            if action == .cancelled { worker.cancel() }
        }
        #expect(entered.isEmpty, "FLAYER_PROP_SEED=\(seed): ran before holder released")
        release.signal()
        let finished = await drained.wait(until: deadline)
        try #require(finished, "FLAYER_PROP_SEED=\(seed) entered=\(entered) completed=\(observed.keys.sorted())")
        #expect(entered == Array(0..<count), "FLAYER_PROP_SEED=\(seed) entered=\(entered)")
        #expect(highWater == 1 && active == 0, "FLAYER_PROP_SEED=\(seed)")
        for id in 0..<count {
            #expect(observed[id] == expected[id], "FLAYER_PROP_SEED=\(seed) worker=\(id) expected=\(expected[id])")
        }
    }

    @Test func failedSQLiteTransactionRollsBackAllWritesAndReopensCleanly() throws {
        let root = try ArtworkTestSupport.scratchFolder("p6-rollback")
        defer { try? FileManager.default.removeItem(at: root) }
        // Resolve the macOS /var -> /private/var alias so createIfMissing:false (SQLITE_OPEN_NOFOLLOW) opens the fixture.
        let file = root.appendingPathComponent("fixture.sqlite")
        let dbPath = try OrganizerFS.systemSpelling(file.path)
        let db = try SQLiteDatabase(path: dbPath)
        defer { db.close() }
        try db.execute("CREATE TABLE ledger(id INTEGER PRIMARY KEY, label TEXT NOT NULL)")
        let insert = "INSERT INTO ledger (id,label) VALUES (?,?)"
        try db.run(insert, [.integer(1), .text("before")])
        #expect(throws: SQLiteError.self) {
            try db.transaction {
                try db.run("UPDATE ledger SET label=? WHERE id=1", [.text("unfinished")])
                try db.run(insert, [.integer(2), .text("unfinished")])
                _ = try db.run(insert, [.integer(1), .text("duplicate")])
            }
        }
        let read = "SELECT id,label FROM ledger ORDER BY id"
        let before: [[String: SQLiteValue]] = [["id": .integer(1), "label": .text("before")]]
        #expect(try db.query(read) == before)
        db.close()
        let reopened = try SQLiteDatabase(path: dbPath, createIfMissing: false)
        defer { reopened.close() }
        #expect(try reopened.query(read) == before)
        try reopened.transaction { _ = try reopened.run(insert, [.integer(2), .text("after")]) }
        reopened.close()
        let reader = try SQLiteDatabase(path: dbPath, readOnly: true, createIfMissing: false)
        defer { reader.close() }
        #expect(try reader.query(read) == before + [["id": .integer(2), "label": .text("after")]])
    }
}
