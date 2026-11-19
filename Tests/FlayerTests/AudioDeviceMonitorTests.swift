import Foundation
import Testing
@testable import Flayer

@MainActor
@Suite("Audio device monitor")
struct AudioDeviceMonitorTests {
    private let speakers = AudioDeviceReading.fake("uid-speakers", "Built-in Speakers", .builtIn, source: .internalSpeaker)
    private let buds = AudioDeviceReading.fake("uid-buds", "Test Buds", .bluetooth)

    private func collect(_ monitor: AudioDeviceMonitor) -> Box {
        let box = Box()
        monitor.onChange = { box.changes.append($0) }
        return box
    }
    @MainActor final class Box { var changes: [AudioDeviceChange] = [] }

    private func idle() async { for _ in 0..<20 { await Task.yield() } }

    @Test func startReadsTheCurrentDeviceWithoutReportingIt() async {
        let source = FakeAudioDeviceSource(speakers)
        let monitor = AudioDeviceMonitor(source: source, settleTime: 1.5, sleep: ManualSettle().sleeper)
        let box = collect(monitor)
        monitor.start()
        await idle()
        #expect(monitor.current == speakers)
        #expect(box.changes.isEmpty)
        #expect(source.isListening && source.startCount == 1)
    }

    @Test func aBurstOfEventsGivesOneChangeAfterTheSettleTime() async {
        let source = FakeAudioDeviceSource(speakers)
        let settle = ManualSettle()
        let monitor = AudioDeviceMonitor(source: source, settleTime: 1.5, sleep: settle.sleeper)
        let box = collect(monitor)
        monitor.start()
        source.current = buds
        source.emit(.deviceListChanged); source.emit(.defaultDeviceChanged); source.emit(.dataSourceChanged)
        #expect(await AudioTestSupport.wait(timeout: 60) { settle.waiting == 3 })
        #expect(box.changes.isEmpty, "nothing is reported before the quiet period ends")
        #expect(settle.requested == [1.5, 1.5, 1.5], "the settle time is the parameter")
        settle.releaseAll()
        #expect(await AudioTestSupport.wait(timeout: 60) { box.changes.count == 1 })
        await idle()
        #expect(box.changes == [AudioDeviceChange(previous: speakers, current: buds)])
        #expect(monitor.current == buds)
    }

    @Test func aDeviceThatEndsWhereItStartedIsNotReported() async {
        let source = FakeAudioDeviceSource(speakers)
        let settle = ManualSettle()
        let monitor = AudioDeviceMonitor(source: source, settleTime: 1.5, sleep: settle.sleeper)
        let box = collect(monitor)
        monitor.start()
        source.current = buds; source.emit(.defaultDeviceChanged)
        source.current = speakers; source.emit(.defaultDeviceChanged)
        #expect(await AudioTestSupport.wait(timeout: 60) { settle.waiting == 2 })
        settle.releaseAll()
        await idle(); await idle()
        #expect(box.changes.isEmpty)
        #expect(monitor.current == speakers)
    }

    @Test func aNewEventRestartsTheWait() async {
        let source = FakeAudioDeviceSource(speakers)
        let settle = ManualSettle()
        let monitor = AudioDeviceMonitor(source: source, settleTime: 1.5, sleep: settle.sleeper)
        let box = collect(monitor)
        monitor.start()
        source.current = buds; source.emit(.defaultDeviceChanged)
        #expect(await AudioTestSupport.wait(timeout: 60) { settle.waiting == 1 })
        // The first wait ends while a newer event is already pending: that wait must not report.
        let usb = AudioDeviceReading.fake("uid-usb", "USB DAC", .usb)
        source.current = usb; source.emit(.deviceListChanged)
        #expect(await AudioTestSupport.wait(timeout: 60) { settle.waiting == 2 })
        settle.releaseAll()
        #expect(await AudioTestSupport.wait(timeout: 60) { box.changes.count >= 1 })
        await idle(); await idle()
        #expect(box.changes == [AudioDeviceChange(previous: speakers, current: usb)])
    }

    @Test func theSameDeviceWithAnotherDataSourceIsAChange() async {
        let source = FakeAudioDeviceSource(speakers)
        let settle = ManualSettle()
        let monitor = AudioDeviceMonitor(source: source, settleTime: 0, sleep: settle.sleeper)
        let box = collect(monitor)
        monitor.start()
        var jack = speakers; jack.dataSource = .headphones
        source.current = jack; source.emit(.dataSourceChanged)
        #expect(await AudioTestSupport.wait(timeout: 60) { settle.waiting == 1 })
        settle.releaseAll()
        #expect(await AudioTestSupport.wait(timeout: 60) { box.changes.count == 1 })
        #expect(box.changes.first?.previous?.dataSource == .internalSpeaker)
        #expect(box.changes.first?.current?.dataSource == .headphones)
        #expect(AudioDeviceClassifier.classify(jack).deviceClass == .wiredHeadphones)
    }

    @Test func aVanishedDeviceIsReportedWithNoCurrent() async {
        let source = FakeAudioDeviceSource(buds)
        let settle = ManualSettle()
        let monitor = AudioDeviceMonitor(source: source, settleTime: 1.5, sleep: settle.sleeper)
        let box = collect(monitor)
        monitor.start()
        source.current = nil; source.emit(.deviceListChanged)
        #expect(await AudioTestSupport.wait(timeout: 60) { settle.waiting == 1 })
        settle.releaseAll()
        #expect(await AudioTestSupport.wait(timeout: 60) { box.changes.count == 1 })
        #expect(box.changes == [AudioDeviceChange(previous: buds, current: nil)])
    }

    @Test func stopRemovesTheListenerAndDropsAPendingChange() async {
        let source = FakeAudioDeviceSource(speakers)
        let settle = ManualSettle()
        let monitor = AudioDeviceMonitor(source: source, settleTime: 1.5, sleep: settle.sleeper)
        let box = collect(monitor)
        monitor.start()
        source.current = buds; source.emit(.defaultDeviceChanged)
        #expect(await AudioTestSupport.wait(timeout: 60) { settle.waiting == 1 })
        monitor.stop()
        #expect(!source.isListening)
        settle.releaseAll()
        await idle(); await idle()
        #expect(box.changes.isEmpty)
        source.emit(.defaultDeviceChanged)
        await idle()
        #expect(settle.waiting == 0, "no timer after stop")
        monitor.start()
        #expect(source.isListening && source.startCount == 2)
    }

    @Test func theListenerIsRemovedWhenTheMonitorIsDestroyed() async {
        let source = FakeAudioDeviceSource(speakers)
        var monitor: AudioDeviceMonitor? = AudioDeviceMonitor(source: source, settleTime: 1.5, sleep: ManualSettle().sleeper)
        monitor?.start()
        #expect(source.isListening)
        weak var weakMonitor = monitor
        monitor = nil
        #expect(weakMonitor == nil, "nothing keeps the monitor alive")
        #expect(!source.isListening)
        #expect(source.stopCount >= 1)
    }

    @Test func aMonitorWaitingForTheSettleTimeDoesNotKeepItselfAlive() async {
        let source = FakeAudioDeviceSource(speakers)
        let settle = ManualSettle()
        var monitor: AudioDeviceMonitor? = AudioDeviceMonitor(source: source, settleTime: 1.5, sleep: settle.sleeper)
        monitor?.start()
        source.current = buds; source.emit(.defaultDeviceChanged)
        #expect(await AudioTestSupport.wait(timeout: 60) { settle.waiting == 1 })
        weak var weakMonitor = monitor
        monitor = nil
        #expect(weakMonitor == nil)
        settle.releaseAll()
        await idle()
        #expect(!source.isListening)
    }

    @Test func reloadReadsWithoutReporting() async {
        let source = FakeAudioDeviceSource(speakers)
        let monitor = AudioDeviceMonitor(source: source, settleTime: 1.5, sleep: ManualSettle().sleeper)
        let box = collect(monitor)
        monitor.start()
        source.current = buds
        #expect(monitor.reload() == buds)
        #expect(monitor.current == buds)
        #expect(box.changes.isEmpty)
    }

    // MARK: The real CoreAudio source (listening only)

    // These two tests register and remove CoreAudio listeners only. They never read the facts of an output device (no name, no UID, no
    // default-output read): the monitor is not started and `currentDefaultOutput()` is not called, so nothing of this machine's devices is read.

    @Test func theRealSourceCanBeCreatedAndDestroyedOneHundredTimes() async {
        var finished = 0
        for _ in 0..<100 {
            let source = CoreAudioDeviceSource()
            source.startListening { _ in }
            source.startListening { _ in }      // replaces the first registration; the source is dropped while listening: deinit removes the listeners
            finished += 1
        }
        await Task.yield()
        #expect(finished == 100, "no crash and no hang while creating and destroying listening sources")
    }

    @Test func theRealSourceCanBeStartedTwiceAndStoppedTwice() {
        let source = CoreAudioDeviceSource()
        var rounds = 0
        for _ in 0..<2 {
            source.startListening { _ in }
            source.startListening { _ in }
            source.stopListening()
            source.stopListening()
            rounds += 1
        }
        #expect(rounds == 2, "listening can start again after it was stopped")
    }
}
