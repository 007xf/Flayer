import Foundation
import Testing
@testable import Flayer

/// The device-switch notice of audio-ui-design section 4: when it shows, when it waits, and its words.
@Suite("Audio device switch notice")
struct AudioDeviceSwitchNoticeTests {
    private typealias T = AudioEffectPolicyTests
    private typealias N = AudioDeviceSwitchNotice

    private func decide(from: AudioDeviceFacts?, to: AudioDeviceFacts, planChanged: Bool = true, mode: AudioEffectMode = .smart, offset: Double = 0,
                        paused: Bool = false, firstOpen: Bool = false) -> N.Decision {
        N.decide(.init(previous: from, current: to, planChanged: planChanged, mode: mode, offset: offset, paused: paused, firstOpen: firstOpen))
    }

    @Test func smartModeAndAChangedPlanNamesTheGroup() {
        #expect(decide(from: T.speakers, to: T.airPods) == .show(text: "已切换到 AirPods Pro · 音效已按耳机调整", symbol: "airpodspro"))
        #expect(decide(from: T.airPods, to: T.speakers) == .show(text: "已切换到 Mac 内置扬声器 · 音效已按扬声器调整", symbol: "laptopcomputer"))
        #expect(decide(from: T.speakers, to: T.hdmi) == .show(text: "已切换到 Denon AVR · 音效已按外接设备调整", symbol: "tv"))
        #expect(decide(from: T.speakers, to: T.usb) == .show(text: "已切换到 桌面音箱 · 音效已按外接设备调整", symbol: "hifispeaker"))
        #expect(decide(from: T.speakers, to: T.bluetooth) == .show(text: "已切换到 WH-1000XM5 · 音效已按耳机调整", symbol: "headphones"))
        #expect(decide(from: T.speakers, to: T.airPlay) == .show(text: "已切换到 客厅 HomePod · 音效已按外接设备调整", symbol: "airplayaudio"))
        #expect(decide(from: T.speakers, to: T.unknown) == .show(text: "已切换到 Mystery DAC · 音效已按外接设备调整", symbol: "questionmark"))
    }

    @Test func aDeviceOffsetIsMentionedWhenThePlanDidNotChange() {
        #expect(decide(from: T.speakers, to: T.airPods, planChanged: false, offset: 0.2) == .show(text: "已切换到 AirPods Pro · 设备延迟 +0.20 秒", symbol: "airpodspro"))
        #expect(decide(from: T.speakers, to: T.airPods, planChanged: false, offset: -0.05) == .show(text: "已切换到 AirPods Pro · 设备延迟 -0.05 秒", symbol: "airpodspro"))
    }

    @Test func otherwiseOnlyTheNameIsShown() {
        #expect(decide(from: T.speakers, to: T.airPods, planChanged: false) == .show(text: "已切换到 AirPods Pro", symbol: "airpodspro"))
        // Only the smart mode follows the device with its effects: another mode never says the effects were adjusted.
        #expect(decide(from: T.speakers, to: T.airPods, planChanged: true, mode: .night) == .show(text: "已切换到 AirPods Pro", symbol: "airpodspro"))
        #expect(decide(from: T.speakers, to: T.airPods, planChanged: true, mode: .custom, offset: 0.1) == .show(text: "已切换到 AirPods Pro · 设备延迟 +0.10 秒", symbol: "airpodspro"))
        #expect(decide(from: T.speakers, to: T.airPods, planChanged: false, offset: 0.001) == .show(text: "已切换到 AirPods Pro", symbol: "airpodspro"), "a hundredth of a second is the resolution")
    }

    @Test func nothingAtLaunchOrOnTheFirstOpen() {
        #expect(decide(from: nil, to: T.airPods) == .none)
        #expect(decide(from: T.speakers, to: T.airPods, firstOpen: true) == .none)
    }

    @Test func nothingWhenTheBurstEndedOnTheDeviceItStartedFrom() {
        #expect(decide(from: T.airPods, to: T.airPods) == .none)
        var renamed = T.airPods
        renamed.name = "Orchard Room's AirPods"
        #expect(decide(from: T.airPods, to: renamed) == .none, "the UID is the identity, not the name")
    }

    @Test func whilePausedTheNoticeWaitsForPlayback() {
        #expect(decide(from: T.speakers, to: T.airPods, paused: true) == .deferUntilPlaying(text: "已切换到 AirPods Pro · 音效已按耳机调整", symbol: "airpodspro"))
        #expect(decide(from: T.airPods, to: T.airPods, paused: true) == .none, "nothing to defer")
        #expect(decide(from: nil, to: T.airPods, paused: true) == .none)
    }

    @Test func aDeviceWithoutANameIsNamedByItsClass() {
        var nameless = T.wired
        nameless.name = ""
        #expect(decide(from: T.speakers, to: nameless) == .show(text: "已切换到 有线耳机 · 音效已按耳机调整", symbol: "headphones"))
    }

    @Test func theSettleTimeIsOneAndAHalfSeconds() {
        #expect(N.settleSeconds == 1.5)
    }

    @Test func airPodsProAndAirPodsHaveTheirOwnSymbols() {
        var plain = T.airPods
        plain.name = "AirPods"
        #expect(N.symbolName(for: plain) == "airpods" && N.symbolName(for: T.airPods) == "airpodspro")
    }
}
