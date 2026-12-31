import Foundation
import Testing
@testable import Flayer

/// The reader of mpv's filter-list syntax that the property read-back uses (pure, no libmpv).
@Suite("mpv filter list syntax")
struct MPVFilterListTests {
    @Test func readsBracketAndLengthQuoting() {
        let bracket = MPVFilterList.parse("lavfi=[volume=0.5,bass=g=4]")
        #expect(bracket == [.init(label: nil, enabled: true, name: "lavfi", value: "volume=0.5,bass=g=4")])
        let graph = "asplit[a][b];[a][b]amix=inputs=2:normalize=0"
        let length = MPVFilterList.parse("lavfi=%\(graph.utf8.count)%" + graph)
        #expect(length == [.init(label: nil, enabled: true, name: "lavfi", value: graph)])
    }

    @Test func readsLabelsDisabledMarksAndSeveralEntries() {
        let text = "lavfi=[aformat=channel_layouts=stereo],@mi:lavfi=[ebur128=metadata=1],@eq:!lavfi=[volume=-3dB],@lim:lavfi=[alimiter=limit=0.891:level=0:latency=1]"
        let entries = MPVFilterList.parse(text)
        #expect(entries?.map(\.label) == [nil, "mi", "eq", "lim"])
        #expect(entries?.map(\.enabled) == [true, true, false, true])
        #expect(entries?.map(\.name) == ["lavfi", "lavfi", "lavfi", "lavfi"])
        #expect(entries?[2].value == "volume=-3dB")
    }

    @Test func lengthQuotingCountsBytesNotCharacters() {
        let graph = "amovie=/Volumes/测试/音频 文件.wav[x];[ain][x]amix"
        #expect(graph.utf8.count > graph.count)
        let text = "@sur:lavfi=%\(graph.utf8.count)%" + graph + ",@lim:lavfi=[alimiter=limit=0.891]"
        let entries = MPVFilterList.parse(text)
        #expect(entries?.count == 2)
        #expect(entries?[0].value == graph)
        #expect(entries?[1].label == "lim")
        // A character count where bytes are required runs into the next entry: not proven, so nil.
        #expect(MPVFilterList.parse("lavfi=%\(graph.count)%" + graph) == nil)
    }

    @Test func nestedBracketsAndEmptyList() {
        #expect(MPVFilterList.parse("") == [])
        let nested = MPVFilterList.parse("lavfi=[a[b]c]")
        #expect(nested?.first?.value == "a[b]c")
    }

    @Test(arguments: ["lavfi=[unterminated", "lavfi=%99%short", "lavfi=%x%y", "@:lavfi=[a]", "lavfi=[a],", ",lavfi=[a]", "lavfi=[a]b",
                      "lavfi=\"quoted\"", "@eq lavfi=[a]"])
    func refusesWhatItCannotReadWithCertainty(text: String) {
        #expect(MPVFilterList.parse(text) == nil)
    }

    private func item(label: String? = nil, enabled: Bool = true, name: String = "lavfi", graph: String? = nil) -> MPVPropertyValue {
        var object: [String: MPVPropertyValue] = ["name": .string(name), "enabled": .flag(enabled)]
        if let label { object["label"] = .string(label) }
        object["params"] = .object(graph.map { ["graph": .string($0)] } ?? [:])
        return .object(object)
    }

    @Test func comparesWithMPVsOwnReading() {
        let graph = "asplit[a][b];[a][b]amix=inputs=2"
        let wanted = "lavfi=[volume=0.5],@eq:lavfi=%\(graph.utf8.count)%" + graph + ",@lim:!lavfi=[alimiter=limit=0.891]"
        let actual = [item(graph: "volume=0.5"), item(label: "eq", graph: graph), item(label: "lim", enabled: false, graph: "alimiter=limit=0.891")]
        #expect(MPVFilterList.matches(wanted: wanted, actual: actual))
        // Each kind of difference is caught.
        #expect(!MPVFilterList.matches(wanted: wanted, actual: Array(actual.dropLast())))
        #expect(!MPVFilterList.matches(wanted: wanted, actual: [actual[0], actual[1], item(label: "lim", enabled: true, graph: "alimiter=limit=0.891")]))
        #expect(!MPVFilterList.matches(wanted: wanted, actual: [actual[0], item(label: "eq2", graph: graph), actual[2]]))
        #expect(!MPVFilterList.matches(wanted: wanted, actual: [actual[0], item(label: "eq", graph: "other"), actual[2]]))
        #expect(!MPVFilterList.matches(wanted: wanted, actual: [item(graph: "volume=0.5"), item(graph: graph), actual[2]]))
    }
}

extension MPVFilterListTests {
    @Test func namedNativeValuesCompareAsBytesNotAsFilterSyntax() {
        let file = "/tmp/雾港的回声,[a]:50%.vpy"
        let first = item(graph: "hflip")
        func entry(_ pairs: [String: String], enabled: Bool = true) -> MPVPropertyValue {
            .object(["name": .string("vapoursynth"), "enabled": .flag(enabled),
                     "params": .object(pairs.mapValues { .string($0) })])
        }
        let second = entry(["file": file, "buffered-frames": "4"])
        let wanted = "lavfi=[hflip],vapoursynth=file=%\(file.utf8.count)%" + file + ":buffered-frames=4"
        #expect(MPVFilterList.parse(wanted)?.count == 2)
        #expect(MPVFilterList.matches(wanted: wanted, actual: [first, second]))
        let bracket = "lavfi=[hflip],vapoursynth=file=[\(file)]:buffered-frames=4"
        #expect(MPVFilterList.matches(wanted: bracket, actual: [first, second]))
        let quoted = "lavfi=[hflip],vapoursynth=file=\"\(file)\":buffered-frames=4"
        #expect(MPVFilterList.matches(wanted: quoted, actual: [first, second]))
        for unproven in ["vapoursynth=file=%010%1234567890", "vapoursynth=file=a'b", "vapoursynth=file=x\\y",
                         "vapoursynth=file=\"unterminated", "vapoursynth=file=%1%雾"] {
            #expect(MPVFilterList.parse(unproven) == nil)
        }
        for mismatch in [[first], [second, first], [first, entry(["file": "x", "buffered-frames": "4"])],
                         [first, entry(["name": file, "buffered-frames": "4"])], [first, entry(["file": file])],
                         [first, entry(["file": file, "buffered-frames": "4", "extra": "true"])],
                         [first, entry(["file": file, "buffered-frames": "4"], enabled: false)]] {
            #expect(!MPVFilterList.matches(wanted: wanted, actual: mismatch))
        }
        #expect(!MPVFilterList.matches(wanted: wanted + ":file=again", actual: [first, second]))
        #expect(!MPVFilterList.matches(wanted: wanted.replacingOccurrences(of: "%\(file.utf8.count)%", with: "%\(file.count)%"), actual: [first, second]))
    }
}
