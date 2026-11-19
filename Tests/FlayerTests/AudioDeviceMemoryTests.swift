import Foundation
import Testing
@testable import Flayer

@Suite("Per-device memory")
struct AudioDeviceMemoryTests {
    @Test func nothingIsRememberedUntilTheUserChangesSomething() {
        let memory = AudioDeviceMemory()
        #expect(memory.entries.isEmpty)
        #expect(!memory.isRemembered("u1"))
        #expect(memory.delayOffset(for: "u1") == 0)
        #expect(memory.effectiveClass(automatic: .bluetoothHeadphones, uid: "u1") == .bluetoothHeadphones)
        #expect(memory.surroundOverride(for: "u1") == nil)
    }

    @Test func eachSettingIsRememberedOnItsOwn() {
        var memory = AudioDeviceMemory()
        do { let changed = memory.setClassOverride(.airPods, uid: "u1", name: "Buds A"); #expect(changed) }
        do { let changed = memory.setDelayOffset(-0.15, uid: "u2", name: "Buds B"); #expect(changed) }
        do { let changed = memory.setSurroundOverride(false, uid: "u3", name: "Phones C"); #expect(changed) }
        #expect(memory.entries.count == 3)
        #expect(memory.effectiveClass(automatic: .unknown, uid: "u1") == .airPods)
        #expect(memory.delayOffset(for: "u1") == 0)
        #expect(memory.delayOffset(for: "u2") == -0.15)
        #expect(memory.effectiveClass(automatic: .unknown, uid: "u2") == .unknown)
        #expect(memory.surroundOverride(for: "u3") == false)
        #expect(memory.entry(for: "u2")?.name == "Buds B")
    }

    @Test func theUserCanChooseOtherExplicitlyAndThatIsNotAutomatic() {
        var memory = AudioDeviceMemory()
        memory.setClassOverride(.unknown, uid: "u1", name: "X")
        #expect(memory.entry(for: "u1")?.classOverride == .unknown)
        #expect(memory.effectiveClass(automatic: .externalSpeakers, uid: "u1") == .unknown)
    }

    @Test func delayHasHundredthResolutionAndALimit() {
        var memory = AudioDeviceMemory()
        memory.setDelayOffset(0.123, uid: "u", name: nil)
        #expect(memory.delayOffset(for: "u") == 0.12)
        memory.setDelayOffset(0.126, uid: "u", name: nil)
        #expect(memory.delayOffset(for: "u") == 0.13)
        memory.setDelayOffset(-3, uid: "u", name: nil)
        #expect(memory.delayOffset(for: "u") == -AudioDeviceMemory.maxOffset)
        memory.setDelayOffset(9, uid: "u", name: nil)
        #expect(memory.delayOffset(for: "u") == AudioDeviceMemory.maxOffset)
        do { let changed = memory.setDelayOffset(.nan, uid: "u", name: nil); #expect(!changed) }
        do { let changed = memory.setDelayOffset(.infinity, uid: "u", name: nil); #expect(!changed) }
        #expect(memory.delayOffset(for: "u") == AudioDeviceMemory.maxOffset, "a value that is not a number changes nothing")
        // Fifty steps of a hundredth do not drift.
        memory.setDelayOffset(0, uid: "u", name: nil)
        var value = 0.0
        for _ in 0..<50 { value += 0.01; memory.setDelayOffset(value, uid: "u", name: nil) }
        #expect(memory.delayOffset(for: "u") == 0.5)
    }

    @Test func settingEverythingBackForgetsTheDevice() {
        var memory = AudioDeviceMemory()
        memory.setDelayOffset(0.2, uid: "u", name: "A")
        memory.setClassOverride(.wiredHeadphones, uid: "u", name: "A")
        do { let changed = memory.setDelayOffset(0, uid: "u", name: "A"); #expect(changed) }
        #expect(memory.isRemembered("u"))
        do { let changed = memory.setClassOverride(nil, uid: "u", name: "A"); #expect(changed) }
        #expect(!memory.isRemembered("u"), "an entry with nothing the user set is not kept")
        do { let changed = memory.setSurroundOverride(nil, uid: "never-seen", name: "B"); #expect(!changed, "clearing what was never set creates nothing") }
        #expect(memory.entries.isEmpty)
    }

    @Test func aChangeThatChangesNothingSaysSo() {
        var memory = AudioDeviceMemory()
        do { let changed = memory.setDelayOffset(0.1, uid: "u", name: "A"); #expect(changed) }
        do { let changed = memory.setDelayOffset(0.1, uid: "u", name: "A"); #expect(!changed) }
        do { let changed = memory.setDelayOffset(0.104, uid: "u", name: "A"); #expect(!changed) }
    }

    @Test func deleteOneAndDeleteAll() {
        var memory = AudioDeviceMemory()
        memory.setDelayOffset(0.1, uid: "a", name: "A")
        memory.setDelayOffset(0.2, uid: "b", name: "B")
        memory.setSurroundOverride(true, uid: "c", name: "C")
        do { let changed = memory.remove(uid: "b"); #expect(changed) }
        do { let changed = memory.remove(uid: "b"); #expect(!changed) }
        #expect(memory.entries.keys.sorted() == ["a", "c"])
        #expect(memory.delayOffset(for: "b") == 0 && memory.effectiveClass(automatic: .airPlay, uid: "b") == .airPlay)
        do { let changed = memory.removeAll(); #expect(changed) }
        do { let changed = memory.removeAll(); #expect(!changed) }
        #expect(memory.entries.isEmpty)
    }

    @Test func theListIsSortedByNameAndRefreshNeverCreates() {
        var memory = AudioDeviceMemory()
        memory.setDelayOffset(0.1, uid: "u-b", name: "Beta 10")
        memory.setDelayOffset(0.1, uid: "u-a", name: "Beta 2")
        memory.setDelayOffset(0.1, uid: "u-c", name: "Alpha")
        #expect(memory.remembered.map(\.uid) == ["u-c", "u-a", "u-b"])
        do { let changed = memory.refreshName(uid: "unknown", name: "X"); #expect(!changed) }
        do { let changed = memory.refreshName(uid: "u-c", name: "Alpha renamed"); #expect(changed) }
        #expect(memory.entry(for: "u-c")?.name == "Alpha renamed")
        #expect(memory.entries.count == 3)
    }

    @Test func aMemoryWrittenWithEveryFieldRoundTrips() throws {
        var memory = AudioDeviceMemory()
        memory.setClassOverride(.externalSpeakers, uid: "a", name: "A")
        memory.setDelayOffset(-0.25, uid: "a", name: "A")
        memory.setSurroundOverride(true, uid: "a", name: "A")
        let data = try JSONEncoder().encode(memory)
        #expect(try JSONDecoder().decode(AudioDeviceMemory.self, from: data) == memory)
    }

    @Test func fieldsAreOptionalOnDisk() throws {
        func decode(_ json: String) throws -> AudioDeviceMemory { try JSONDecoder().decode(AudioDeviceMemory.self, from: Data(json.utf8)) }
        #expect(try decode("{}").entries.isEmpty)
        #expect(try decode(#"{"entries":{}}"#).entries.isEmpty)
        let onlyDelay = try decode(#"{"entries":{"u":{"delayOffset":0.3}}}"#)
        #expect(onlyDelay.delayOffset(for: "u") == 0.3)
        #expect(onlyDelay.entry(for: "u")?.name == nil)
        let onlyClass = try decode(#"{"entries":{"u":{"classOverride":"airPods"}}}"#)
        #expect(onlyClass.effectiveClass(automatic: .unknown, uid: "u") == .airPods)
    }

    @Test func whatCannotBeReadIsDroppedAndTheRestSurvives() throws {
        func decode(_ json: String) throws -> AudioDeviceMemory { try JSONDecoder().decode(AudioDeviceMemory.self, from: Data(json.utf8)) }
        // A class from a newer build, a text where a number belongs, an entry that is not an object, a non-finite number.
        let memory = try decode(#"""
        {"entries":{"a":{"classOverride":"holographic","delayOffset":0.2},
                    "b":{"delayOffset":"soon","surroundOverride":true},
                    "c":"junk",
                    "d":{"delayOffset":7},
                    "e":{},
                    "":{"delayOffset":0.1}},
         "futureKey":[1,2,3]}
        """#)
        #expect(memory.entry(for: "a")?.classOverride == nil)
        #expect(memory.delayOffset(for: "a") == 0.2)
        #expect(memory.entry(for: "b")?.surroundOverride == true)
        #expect(memory.delayOffset(for: "b") == 0)
        #expect(!memory.isRemembered("c"))
        #expect(memory.delayOffset(for: "d") == AudioDeviceMemory.maxOffset)
        #expect(!memory.isRemembered("e"), "an empty entry is not a remembered device")
        #expect(!memory.isRemembered(""))
        #expect(try decode(#"{"entries":[1,2]}"#).entries.isEmpty)
    }

    // MARK: Store

    @MainActor
    private final class Disk {
        var data: Data?
        var writes = 0
    }

    @MainActor @Test func theStorePersistsOnlyRealChangesAndRemovesTheValueWhenEmpty() throws {
        let disk = Disk()
        let store = AudioDeviceMemoryStore(load: { disk.data }, save: { disk.data = $0; disk.writes += 1 })
        var notified = 0
        store.onChange = { _ in notified += 1 }
        #expect(disk.data == nil && disk.writes == 0, "nothing is written for a user who changed nothing")
        store.setDelayOffset(0.1, uid: "u", name: "A")
        store.setDelayOffset(0.1, uid: "u", name: "A")
        #expect(disk.writes == 1 && notified == 1)
        let reloaded = AudioDeviceMemoryStore(load: { disk.data }, save: { _ in })
        #expect(reloaded.memory.delayOffset(for: "u") == 0.1)
        store.setClassOverride(.airPods, uid: "v", name: "B")
        store.remove(uid: "u")
        #expect(store.memory.entries.keys.sorted() == ["v"])
        store.removeAll()
        #expect(disk.data == nil, "an empty memory leaves no stored value")
        #expect(store.memory.entries.isEmpty)
    }

    // MARK: Size bounds (F6)

    @Test func atMostSixtyFourDevicesAreRememberedAndTheLeastRecentlyWrittenGoesFirst() {
        var memory = AudioDeviceMemory()
        for i in 0..<AudioDeviceMemory.maxEntries { memory.setDelayOffset(0.1, uid: "u\(i)", name: "Dev \(i)") }
        #expect(memory.entries.count == 64 && AudioDeviceMemory.maxEntries == 64)
        memory.setDelayOffset(0.2, uid: "u0", name: "Dev 0")          // u0 is now the most recently written, u1 the oldest
        memory.setDelayOffset(0.1, uid: "new", name: "New")
        #expect(memory.entries.count == 64)
        #expect(memory.isRemembered("u0") && memory.isRemembered("new") && !memory.isRemembered("u1"), "u1 was the least recently written")
        memory.setSurroundOverride(true, uid: "new2", name: "New 2")
        #expect(!memory.isRemembered("u2") && memory.isRemembered("u3"), "then u2, in write order")
        #expect(memory.entries.count == 64)
    }

    @Test func aWriteThatChangesNothingDoesNotRefreshTheOrder() {
        var memory = AudioDeviceMemory()
        for i in 0..<64 { memory.setDelayOffset(0.1, uid: "u\(i)", name: "D") }
        do { let changed = memory.setDelayOffset(0.1, uid: "u0", name: "D"); #expect(!changed) }
        memory.setDelayOffset(0.1, uid: "extra", name: "D")
        #expect(!memory.isRemembered("u0"), "a no-op write is not a use")
    }

    @Test func theNewestEntryIsNeverTheOneDroppedEvenWithEqualOrder() throws {
        var json = "{\"entries\":{"
        json += (0..<70).map { "\"k\(String(format: "%02d", $0))\":{\"delayOffset\":0.1}" }.joined(separator: ",") + "}}"
        var memory = try JSONDecoder().decode(AudioDeviceMemory.self, from: Data(json.utf8))
        #expect(memory.entries.count == 64, "a stored file above the cap is cut on load")
        #expect(memory.isRemembered("k69") && !memory.isRemembered("k00"), "equal order: the smaller UID goes first, deterministically")
        memory.setDelayOffset(0.2, uid: "fresh", name: "F")
        #expect(memory.isRemembered("fresh") && memory.entries.count == 64)
    }

    @Test func aStoredNameIsAtMost128CharactersAndNoGraphemeIsCut() {
        var memory = AudioDeviceMemory()
        let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}"     // one Character of five scalars
        let long = String(repeating: family, count: 200)
        memory.setDelayOffset(0.1, uid: "u", name: long)
        let stored = memory.entry(for: "u")?.name ?? ""
        #expect(stored.count == 128 && stored == String(repeating: family, count: 128))
        memory.setDelayOffset(0.1, uid: "v", name: String(repeating: "a", count: 128))
        #expect(memory.entry(for: "v")?.name?.count == 128, "exactly the limit is kept whole")
        memory.refreshName(uid: "v", name: String(repeating: "b", count: 300))
        #expect(memory.entry(for: "v")?.name == String(repeating: "b", count: 128), "a renamed device is limited too")
        let decoded = try? JSONDecoder().decode(AudioDeviceMemory.self, from: Data("{\"entries\":{\"w\":{\"delayOffset\":0.1,\"name\":\"\(String(repeating: "c", count: 500))\"}}}".utf8))
        #expect(decoded?.entry(for: "w")?.name?.count == 128, "a long stored name is cut on load")
    }

    @Test func aRecordWrittenBeforeTheOrderFieldStillDecodesAndCountsAsTheOldest() throws {
        let old = #"{"entries":{"a":{"name":"Old A","delayOffset":0.12,"recognisedClass":"airPods"},"b":{"surroundOverride":true}}}"#
        var memory = try JSONDecoder().decode(AudioDeviceMemory.self, from: Data(old.utf8))
        #expect(memory.delayOffset(for: "a") == 0.12 && memory.entry(for: "a")?.name == "Old A" && memory.surroundOverride(for: "b") == true)
        #expect(memory.entry(for: "a")?.stamp == 0)
        memory.setDelayOffset(0.3, uid: "c", name: "C")
        #expect((memory.entry(for: "c")?.stamp ?? 0) > 0, "new writes come after every old record")
        // What the current build writes loads again, order included.
        let again = try JSONDecoder().decode(AudioDeviceMemory.self, from: JSONEncoder().encode(memory))
        #expect(again == memory)
    }

    @Test func aStoredStampAtTheLargestIntegerIsClampedAndTheNextWriteDoesNotOverflow() throws {
        let stored = #"{"entries":{"a":{"delayOffset":0.12,"stamp":9223372036854775807},"b":{"surroundOverride":true,"stamp":-5}}}"#
        var memory = try JSONDecoder().decode(AudioDeviceMemory.self, from: Data(stored.utf8))
        #expect(memory.entry(for: "a")?.stamp == AudioDeviceMemoryEntry.maxStamp, "a stamp above the limit is read as the limit")
        #expect(memory.entry(for: "b")?.stamp == 0, "a negative stamp is read as 0")
        let first = memory.setDelayOffset(0.3, uid: "c", name: "C")     // must not trap
        let second = memory.setDelayOffset(0.4, uid: "c", name: "C")
        #expect(first && second, "changed writes after a huge stored stamp are accepted")
        #expect((memory.entry(for: "c")?.stamp ?? 0) <= AudioDeviceMemoryEntry.maxStamp)
        #expect(memory.delayOffset(for: "c") == 0.4 && memory.delayOffset(for: "a") == 0.12)
    }

    @MainActor @Test func aStoreOnAnUnreadableValueStartsEmpty() {
        let store = AudioDeviceMemoryStore(load: { Data("not json".utf8) }, save: { _ in })
        #expect(store.memory.entries.isEmpty)
    }

    @MainActor @Test func theDefaultsStoreRoundTripsInAScratchSuite() throws {
        let suite = "flayer.audio.devices.tests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = AudioDeviceMemoryStore(defaults: defaults)
        first.setSurroundOverride(true, uid: "u", name: "Phones")
        let second = AudioDeviceMemoryStore(defaults: defaults)
        #expect(second.memory.surroundOverride(for: "u") == true)
        second.removeAll()
        #expect(defaults.data(forKey: AudioDeviceMemoryStore.defaultsKey) == nil)
    }
}
