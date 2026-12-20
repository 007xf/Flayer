import Testing
@testable import Flayer

struct ABLoopRulesTests {
    @Test func neitherPointIsRequiredBeforeTheOther() {
        let empty = ABLoopRules.availability(position: 0, loop: .init())
        #expect(empty.a && empty.b && !empty.clear)
        let onlyB = ABLoopRules.availability(position: 11, loop: .init(end: 10))
        #expect(!onlyB.a && onlyB.b && onlyB.clear)
        let onlyA = ABLoopRules.availability(position: 9, loop: .init(start: 10))
        #expect(onlyA.a && !onlyA.b && onlyA.clear)
    }

    @Test func endpointsAreStrict() {
        let loop = FlayerABLoop(start: 10, end: 20)
        #expect(!ABLoopRules.availability(position: 20, loop: loop).a)
        #expect(!ABLoopRules.availability(position: 10, loop: loop).b)
        let between = ABLoopRules.availability(position: 15, loop: loop)
        #expect(between.a && between.b && between.clear)
    }

    @Test func capsulesDispatchTheCatalogCommands() throws {
        let catalog = try CommandCatalog()
        var sent: [FlayerCommandID] = []
        for control in [ABLoopRules.Control.a, .b, .clear] { control.perform { sent.append($0) } }
        #expect(sent == [ABLoopCommands.markA, ABLoopCommands.markB, ABLoopCommands.clear])
        #expect(sent.map(\.rawValue) == ["flayer.menu.101_0_9_10_0", "flayer.menu.101_0_9_10_5", "flayer.ab.clear"])
        #expect(sent.compactMap { catalog.record(for: $0)?.action?.name } == ["markA", "markB", "clearAB"])
    }
}
