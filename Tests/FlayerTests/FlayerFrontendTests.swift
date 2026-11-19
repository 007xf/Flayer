import Foundation
import AppKit
import SwiftUI
import Testing
@testable import Flayer

@Suite("Flayer frontend")
struct FlayerFrontendTests {
    @Test func classicShortcutsMapToMacModifiers() throws {
        let chord = try #require(FlayerKeyChord(classic: "Ctrl+Alt+Left"))
        #expect(chord.key == "left" && chord.command && chord.option && !chord.shift && !chord.control)
        #expect(chord.display == "⌥⌘←")
        #expect(FlayerKeyChord(classic: "Shift+PgDn")?.key == "pagedown")
        #expect(FlayerKeyChord(classic: "Numpad6")?.key == "keypad6")
        #expect(FlayerKeyChord(classic: "Enter")?.key == "return")
        #expect(FlayerKeyChord(classic: "Alt+BackSpace")?.key == "delete")
        #expect(FlayerKeyChord(classic: "Del")?.key == "forwarddelete")
        #expect(FlayerKeyChord(classic: "F12")?.key == "f12")
        #expect(FlayerKeyChord(classic: "\\orInsert")?.key == "\\")
        #expect(FlayerKeyChord(classic: "Hyper+X") == nil)
        #expect(FlayerKeyChord(classic: "Ctrl+") == nil)
    }

    @Test func keyEventsProduceChords() throws {
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift], timestamp: 0,
                                                  windowNumber: 0, context: nil, characters: "K", charactersIgnoringModifiers: "k",
                                                  isARepeat: false, keyCode: 40))
        let chord = try #require(FlayerKeyChord(event: event))
        #expect(chord == FlayerKeyChord(key: "k", command: true, shift: true))
        let arrow = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                                  characters: "\u{F702}", charactersIgnoringModifiers: "\u{F702}", isARepeat: false, keyCode: 123))
        #expect(FlayerKeyChord(event: arrow)?.key == "left")
    }

    @Test func preferencesDecodeOlderFilesWithDefaults() throws {
        let json = #"{"version":0,"seekStepShort":12,"livePolicy":"720","subtitleStyle":{"fontSize":60,"textColorRGBA":4294967295,"outlineColorRGBA":255,"outlineWidth":3,"shadowOffset":1,"backgroundRGBA":0,"bottomMarginPercent":8,"overrideASS":true},"unknownKey":true}"#
        let prefs = try JSONDecoder().decode(FlayerPreferences.self, from: Data(json.utf8))
        #expect(prefs.version == FlayerPreferences.currentVersion)
        #expect(prefs.seekStepShort == 12)
        #expect(prefs.seekStepLong == 30)
        #expect(prefs.resumePlayback)
        #expect(prefs.subtitleStyle.fontSize == 60 && prefs.subtitleStyle.overrideASS)
        #expect(prefs.liveQualityPolicy == .maximumHeight(720))
        let broken = try JSONDecoder().decode(FlayerPreferences.self, from: Data(#"{"seekStepShort":"fast","deinterlace":"sideways"}"#.utf8))
        #expect(broken.seekStepShort == 5 && broken.deinterlace == .off)
    }

    @Test func preferencesRoundTripAndDerivedValues() throws {
        var prefs = FlayerPreferences()
        prefs.defaultEngine = "avfoundation"
        prefs.livePolicy = "dataSaver"
        prefs.translatedPosition = "above"
        prefs.translatedScale = 0.8
        prefs.subtitleLanguages = "ja, en"
        prefs.glossary = [SubtitleGlossaryEntry(source: "Flayer", target: "Flayer")]
        let decoded = try JSONDecoder().decode(FlayerPreferences.self, from: JSONEncoder().encode(prefs))
        #expect(decoded == prefs)
        #expect(decoded.engine == .avfoundation)
        #expect(decoded.liveQualityPolicy == .dataSaver)
        #expect(decoded.translationLayout.translatedPosition == .above)
        #expect(FlayerPreferences.languageList(decoded.subtitleLanguages) == ["ja", "en"])
        #expect(FlayerPreferences().engine == nil)
        #expect(FlayerPreferences().liveQualityPolicy == .best)
    }

    @Test func timeFieldParsesAndFormats() {
        #expect(FlayerTimeField.parse("1:02:03") == 3723)
        #expect(FlayerTimeField.parse("02:03.5") == 123.5)
        #expect(FlayerTimeField.parse("90") == 90)
        #expect(FlayerTimeField.parse("1：00") == 60)
        #expect(FlayerTimeField.parse("1:2:3:4") == nil)
        #expect(FlayerTimeField.parse("-5") == nil)
        #expect(FlayerTimeField.parse("abc") == nil)
        #expect(FlayerTimeField.format(3723) == "1:02:03")
        #expect(FlayerTimeField.format(61.25) == "0:01:01.250")
    }

    @Test func recordingDialogOffersOnlyFormatsTheRuntimeAccepts() {
        #expect(FlayerRecordingDialog.formats(for: .recordVideo) == [.mp4])
        #expect(FlayerRecordingDialog.formats(for: .recordAudio) == [.audioM4A, .audioWAV])
        #expect(FlayerRecordingDialog.formats(for: .recordPackets) == [.nativePackets])
        #expect(FlayerRecordingDialog.fileName("片名", .audioWAV).hasSuffix(".wav"))
    }

    @MainActor @Test func vodDanmakuEmitsInOrderAndSkipsOnSeek() {
        let items = (0..<5).map { FlayerDanmakuItem(id: "\($0)", text: "弹幕\($0)", time: Double($0) + 0.5) }
        let timeline = FlayerVODDanmaku(title: "测试", items: items.reversed(), mediaURL: nil)
        #expect(timeline.items.map(\.id) == ["0", "1", "2", "3", "4"])
        func ids(_ position: Double, playing: Bool = true) -> [String] { timeline.advance(to: position, rate: 1, playing: playing).map(\.id) }
        #expect(ids(0) == [])                 // first call only positions the cursor
        #expect(ids(0.8) == ["0"])
        #expect(ids(1.6) == ["1"])
        #expect(ids(1.7, playing: false) == [])
        #expect(ids(4.2) == [])               // jump: 2 and 3 are not replayed
        #expect(ids(4.8) == ["4"])
        #expect(ids(0.3) == [])               // seek backwards re-positions
        #expect(ids(1.0) == ["0"])
    }

    @Test func vodDanmakuCapsBursts() async {
        let items = (0..<100).map { FlayerDanmakuItem(id: "\($0)", text: "x", time: 1) }
        await MainActor.run {
            let timeline = FlayerVODDanmaku(title: "密集", items: items, mediaURL: nil)
            _ = timeline.advance(to: 0.5, rate: 1, playing: true)
            #expect(timeline.advance(to: 1.2, rate: 1, playing: true).count == 40)
        }
    }

    @MainActor @Test func playbackInfoColorHelperUsesRGBA() {
        let color = NSColor(Color(rgba: 0xFF000080)).usingColorSpace(.sRGB)
        #expect(abs((color?.redComponent ?? 0) - 1) < 0.01)
        #expect(abs((color?.alphaComponent ?? 0) - 128.0 / 255) < 0.01)
    }
}

