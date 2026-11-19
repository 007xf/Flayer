import Foundation
import Testing
@testable import Flayer

@Suite("Audio delay ledger")
struct AudioDelayLedgerTests {
    @Test func theUserDelayAloneIsWrittenUnchangedLikeTheExistingCode() {
        // PlaybackCoordinator.setAudioDelay and FlayerMediaCommandService.delaysForNewFile write the user's value as audio-delay as is.
        for value in [0.0, 0.05, -0.05, 0.25, -0.35, 1.5] {
            #expect(AudioDelayLedger(userDelay: value).audioDelay == value)
        }
    }

    @Test func theThreePartsAddWithTheirSigns() {
        let ledger = AudioDelayLedger(userDelay: 0.30, deviceOffset: -0.12, filterLatency: 0.032)
        #expect(ledger.audioDelay == 0.148)
        // A device that needs the sound earlier gets a negative offset, a filter that holds the sound back is compensated by less delay.
        #expect(AudioDelayLedger(deviceOffset: -0.2).audioDelay == -0.2)
        #expect(AudioDelayLedger(filterLatency: 0.05).audioDelay == -0.05)
        #expect(AudioDelayLedger(deviceOffset: 0.05, filterLatency: 0.05).audioDelay == 0)
    }

    @Test func theUserPartComesBackFromWhatMPVReports() {
        let ledger = AudioDelayLedger(userDelay: 0.2, deviceOffset: -0.12, filterLatency: 0.03)
        #expect(ledger.userDelay(fromMPV: ledger.audioDelay) == 0.2)
        // The stepper moved mpv's value by +0.05: the user's part moved by the same amount, the others did not.
        #expect(ledger.userDelay(fromMPV: ledger.audioDelay + 0.05) == 0.25)
        #expect(ledger.userDelay(fromMPV: .nan) == AudioDelayLedger(deviceOffset: -0.12, filterLatency: 0.03).userDelay(fromMPV: 0))
    }

    @Test func aDeviceSwitchKeepsTheUserPartApart() {
        // On the first device mpv holds user + device 1; after the switch the same user part gets device 2.
        let user = 0.10
        let first = AudioDelayLedger(userDelay: user, deviceOffset: 0.08)
        let held = first.audioDelay
        let recovered = first.userDelay(fromMPV: held)
        #expect(recovered == user)
        #expect(AudioDelayLedger(userDelay: recovered, deviceOffset: 0).audioDelay == user, "speakers: no device part")
        #expect(AudioDelayLedger(userDelay: recovered, deviceOffset: -0.2).audioDelay == -0.1)
    }

    @Test func localFilesAndLiveStreamsGetTheSameValue() {
        // The per-file plan: 0 for the default per-file policy, the saved value for the others, nil when there is none.
        #expect(AudioDelayLedger.valueForOpen(userDelayPlan: 0, deviceOffset: -0.15) == -0.15)
        #expect(AudioDelayLedger.valueForOpen(userDelayPlan: nil, deviceOffset: -0.15) == -0.15)
        #expect(AudioDelayLedger.valueForOpen(userDelayPlan: 0.2, deviceOffset: -0.15) == 0.05)
        #expect(AudioDelayLedger.valueForOpen(userDelayPlan: 0, deviceOffset: 0) == 0, "no device part: the old behaviour")
        #expect(AudioDelayLedger.valueForOpen(userDelayPlan: 0, deviceOffset: 0.1, filterLatency: 0.04) == 0.06)
    }

    @Test func sumsOfHundredthsHaveNoFloatingPointNoise() {
        var total = 0.0
        for _ in 0..<10 { total = AudioDelayLedger(userDelay: total, deviceOffset: 0.01).audioDelay }
        #expect(total == 0.1)
        #expect(AudioDelayLedger(userDelay: 0.1, deviceOffset: 0.2).audioDelay == 0.3)
        #expect(AudioDelayLedger(userDelay: 0.7, deviceOffset: 0.1).audioDelay == 0.8)
    }

    @Test func nonsenseInputsAreHarmless() {
        let ledger = AudioDelayLedger(userDelay: .nan, deviceOffset: .infinity, filterLatency: -1)
        #expect(ledger.audioDelay == 0)
        #expect(ledger.filterLatency == 0, "a filter cannot make the sound earlier")
    }

    @Test func theDeviceMemoryFeedsTheLedger() {
        var memory = AudioDeviceMemory()
        memory.setDelayOffset(-0.13, uid: "buds", name: "Test Buds")
        let onBuds = AudioDelayLedger.valueForOpen(userDelayPlan: 0, deviceOffset: memory.delayOffset(for: "buds"))
        let onSpeakers = AudioDelayLedger.valueForOpen(userDelayPlan: 0, deviceOffset: memory.delayOffset(for: "speakers"))
        #expect(onBuds == -0.13)
        #expect(onSpeakers == 0, "a device nobody changed gets no offset")
    }
}
