import Foundation
import Testing
@testable import Flayer

@Suite("Session slots")
@MainActor struct FlayerSessionSlotsTests {
    private final class Box { var count = 0 }
    private static let box = FlayerSessionSlotKey<Box>("test.box")
    private static let number = FlayerSessionSlotKey<Int>("test.number")

    @Test func aSlotIsEmptyUntilSetAndNilRemovesIt() {
        let slots = FlayerSessionSlots()
        #expect(slots.value(for: Self.number) == nil)
        slots.set(3, for: Self.number)
        #expect(slots.value(for: Self.number) == 3)
        slots.set(nil, for: Self.number)
        #expect(slots.value(for: Self.number) == nil)
    }

    @Test func orInsertMakesTheValueOnceAndKeepsTheReference() {
        let slots = FlayerSessionSlots()
        var made = 0
        let first = slots.value(for: Self.box, orInsert: { made += 1; return Box() })
        first.count = 7
        let second = slots.value(for: Self.box, orInsert: { made += 1; return Box() })
        #expect(made == 1)
        #expect(second === first)
        #expect(second.count == 7)
    }

    @Test func removeAllEmptiesEverySlot() {
        let slots = FlayerSessionSlots()
        slots.set(1, for: Self.number)
        slots.set(Box(), for: Self.box)
        slots.removeAll()
        #expect(slots.value(for: Self.number) == nil)
        #expect(slots.value(for: Self.box) == nil)
    }

    @Test func eachSessionHasItsOwnSlots() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-slots-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func session() -> FlayerSession {
            FlayerSession(controller: PlaybackCoordinator(
                configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                playlist: PlaylistStore(fileURL: folder.appendingPathComponent(UUID().uuidString + ".json")),
                library: MediaLibrary(databaseURL: folder.appendingPathComponent(UUID().uuidString + ".sqlite"))))
        }
        let a = session(), b = session()
        a.slots.set(5, for: Self.number)
        #expect(b.slots.value(for: Self.number) == nil)
    }
}
