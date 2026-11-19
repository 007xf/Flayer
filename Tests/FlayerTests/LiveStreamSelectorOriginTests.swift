import Foundation
import Testing
@testable import Flayer

private actor OriginProbeCalls {
    private var ids: [String] = []
    func append(_ id: String) { ids.append(id) }
    func snapshot() -> Set<String> { Set(ids) }
    private var done: Set<String> = []
    func finish(_ id: String) { done.insert(id) }
    func finished() -> Set<String> { done }
}

@Suite("Same-quality probe origin coverage")
struct LiveStreamSelectorOriginTests {
    @Test func duplicateOriginCannotExcludeAFastThirdCDNOrIntroduceLowerQuality() async throws {
        let calls = OriginProbeCalls()
        let candidates = [
            candidate("al", "https://a.example.com/primary.flv"),
            candidate("al-alternate", "https://A.EXAMPLE.COM:443/alternate.flv"),
            candidate("hs", "https://b.example.com/stream.flv"),
            candidate("tx", "https://c.example.com/stream.flv"),
            candidate("low", "https://fast.example.com/low.flv", variant: "720p")
        ]
        let measured = try await LiveSelectionTiming.measure(candidates) {
            let clock = ProbeClock()
            let timed = LiveStreamSelector { item, _ in
                await calls.append(item.id)
                try await Task.sleep(nanoseconds: item.id == "tx" ? 20_000_000 : 2_000_000_000)
                await calls.finish(item.id)
                clock.note()
                return 4096
            }
            let selected = try await timed.select(candidates, session: .init(), platformID: "fixture")
            let lag = try #require(clock.lag())
            #expect(selected.id == "tx" && selected.variantID == "1080p")
            return lag
        }
        #expect(await calls.snapshot() == ["al", "hs", "tx"])
        // The two slow probes were cancelled, not waited for: neither ran to the end of its two seconds.
        #expect(await calls.finished() == ["tx"])
        #expect(measured.lag < measured.allowance, "returned \(measured.lag) s after the fast line answered")
    }

    @Test func sameOriginAlternativesStillFillTheAvailableProbeBudget() async throws {
        let calls = OriginProbeCalls()
        let candidates = (0..<4).map { candidate("path\($0)", "https://one.example.com/\($0).flv") }
        let selector = LiveStreamSelector { item, _ in
            await calls.append(item.id)
            try await Task.sleep(nanoseconds: item.id == "path1" ? 20_000_000 : 2_000_000_000)
            return 4096
        }
        let selected = try await selector.select(candidates, session: .init(), platformID: "fixture")
        #expect(selected.id == "path1")
        #expect(await calls.snapshot() == ["path0", "path1", "path2"])
    }

    @Test func distinctPortsAreIndependentOrigins() async throws {
        let calls = OriginProbeCalls()
        let candidates = [
            candidate("default", "https://one.example.com/a.flv"),
            candidate("same-default", "https://one.example.com:443/b.flv"),
            candidate("same-again", "https://one.example.com/c.flv"),
            candidate("other-port", "https://one.example.com:8443/d.flv"),
            candidate("other-host", "https://two.example.com/e.flv")
        ]
        let selector = LiveStreamSelector { item, _ in
            await calls.append(item.id)
            try await Task.sleep(nanoseconds: item.id == "other-port" ? 20_000_000 : 2_000_000_000)
            return 4096
        }
        let selected = try await selector.select(candidates, session: .init(), platformID: "fixture")
        #expect(selected.id == "other-port")
        #expect(await calls.snapshot() == ["default", "other-port", "other-host"])
    }

    private func candidate(_ id: String, _ text: String, variant: String = "1080p") -> LiveStreamCandidate {
        .init(id: id, variantID: variant, label: variant, url: URL(string: text)!,
              transport: .flv, lineID: id, height: variant == "1080p" ? 1080 : 720)
    }
}
