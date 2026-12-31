import AppKit
import os
import Testing
@testable import Flayer

/// Hold only delivery of the production queue acknowledgement. The actual rest,
/// retry, stop and drawing state machines remain the ones used by MPVVideoView.
private final class RestMainInbox: Sendable {
    typealias Action = @MainActor @Sendable () -> Void
    private let actions = OSAllocatedUnfairLock(initialState: [Action]())
    private let posted = DispatchSemaphore(value: 0)
    var dispatch: MPVDrawingRest.MainDispatch {
        { [self] action in
            actions.withLock { $0.append(action) }
            posted.signal()
        }
    }
    func take() -> Action? {
        guard posted.wait(timeout: .now() + 5) == .success else { return nil }
        return actions.withLock { $0.isEmpty ? nil : $0.removeFirst() }
    }
    var pending: Int { actions.withLock { $0.count } }
}

private final class RestQueueGate: Sendable {
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    private let escaped = OSAllocatedUnfairLock(initialState: false)
    var didEscape: Bool { escaped.withLock { $0 } }
    func park(on queue: DispatchQueue) {
        queue.async { [self] in
            entered.signal()
            // Deadlock escape only; assertions require entry *while* the gate is held.
            if release.wait(timeout: .now() + 5) == .timedOut {
                escaped.withLock { $0 = true }
            }
        }
    }
}

private final class RestCommitGate: MPVCommitObserver, Sendable {
    private let fire: @Sendable () -> Void
    private let retired = OSAllocatedUnfairLock(initialState: false)
    init(_ fire: @escaping @Sendable () -> Void) { self.fire = fire }
    func cancel() { retired.withLock { $0 = true } }
    func deliver() { if !retired.withLock({ $0 }) { fire() } }
}

@MainActor
private final class RestCallerReceipt {
    var continuation: CheckedContinuation<Bool, Never>?
    func finish(_ workRan: Bool) {
        let pending = continuation
        continuation = nil
        pending?.resume(returning: workRan)
    }
}

@Suite("MPV drawing rest entry", .serialized)
struct MPVDrawingRestTests {
    @MainActor
    private func view(_ renderer: MPVRenderer, inbox: RestMainInbox,
                      limit: DispatchTimeInterval = .milliseconds(100),
                      waitEnded: (@Sendable (Bool) -> Void)? = nil) -> MPVVideoView {
        let layer = MPVVideoLayer(renderer: renderer, environment: LayerTimeline().environment(),
                                  drawingRestLimit: limit, drawingRestDispatch: inbox.dispatch,
                                  drawingRestWaitEnded: waitEnded)
        renderer.setUpdateHandler(nil)
        return MPVVideoView(videoLayer: layer)
    }

    @MainActor
    private func detachBackingLayer(_ view: MPVVideoView) {
        // A windowless NSView still participates in CA's implicit transaction
        // ownership. Detach its hosting relationship before the test releases
        // the last application reference, as a removed film surface would.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        view.layer = nil
        view.wantsLayer = false
        CATransaction.commit()
    }

    @MainActor
    private func retireDetachedTransactions() {
        CATransaction.flush()
        CFRunLoopRunInMode(.defaultMode, 0, false)
        CATransaction.flush()
    }

    @MainActor @Test func baselineBackingLayerOwnershipIsIndependentOfPendingRest() async throws {
        // A no-rest control with precisely the original backing-layer fixture:
        // the old weak-reference failure is not itself proof of a rest retain.
        var control: MPVBackend? = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL))
        weak var controlRenderer = control?.renderer
        weak var controlView: MPVVideoView?
        weak var controlLayer: MPVVideoLayer?
        autoreleasepool {
            guard let renderer = control?.renderer else { return }
            let layer = MPVVideoLayer(renderer: renderer, environment: LayerTimeline().environment())
            let view = MPVVideoView(videoLayer: layer)
            controlView = view
            controlLayer = layer
        }
        control = nil
        print("No-rest backing lifetime before transaction retirement: viewReleased=\(controlView == nil), layerReleased=\(controlLayer == nil), rendererReleased=\(controlRenderer == nil)")
        retireDetachedTransactions()
        print("No-rest backing lifetime after transaction retirement: layerReleased=\(controlLayer == nil), rendererReleased=\(controlRenderer == nil)")

        var detached: MPVBackend? = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL))
        weak var detachedRenderer = detached?.renderer
        weak var detachedView: MPVVideoView?
        weak var detachedLayer: MPVVideoLayer?
        autoreleasepool {
            guard let renderer = detached?.renderer else { return }
            let layer = MPVVideoLayer(renderer: renderer, environment: LayerTimeline().environment())
            let view = MPVVideoView(videoLayer: layer)
            detachedView = view
            detachedLayer = layer
            detachBackingLayer(view)
        }
        retireDetachedTransactions()
        detached = nil
        print("No-rest detached fixture: viewReleased=\(detachedView == nil), layerReleased=\(detachedLayer == nil), rendererReleased=\(detachedRenderer == nil)")
        #expect(detachedView == nil && detachedLayer == nil && detachedRenderer == nil)
    }

    @MainActor @Test func mainNeverWaitsAndDoneReleasesTheAcknowledgedQueue() async throws {
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL))
        let renderer = backend.renderer, inbox = RestMainInbox(), gate = RestQueueGate()
        let expirations = OSAllocatedUnfairLock(initialState: [Bool]())
        let view = view(renderer, inbox: inbox, waitEnded: { expired in
            expirations.withLock { $0.append(expired) }
        })
        await WindowlessLayer.drain(renderer)
        gate.park(on: renderer.displayQueue)
        do {
            try #require(gate.entered.wait(timeout: .now() + 5) == .success)
            let marker = DispatchSemaphore(value: 0)
            var runs = 0
            var lateDone: (() -> Void)?
            view.whileDrawingRests { done in
                runs += 1
                #expect(Thread.isMainThread)
                renderer.displayQueue.async { marker.signal() }
                // This is a wait on an actual queue marker, not a sleep. The
                // 5 ms bound is far below the production 100 ms rest deadline.
                #expect(marker.wait(timeout: .now() + .milliseconds(5)) == .timedOut,
                        "the acknowledged queue must remain parked before done")
                done()
                #expect(marker.wait(timeout: .now() + 5) == .success,
                        "done releases the queue even before work returns")
                #expect(expirations.withLock { $0 } == [false],
                        "done, not the 100 ms timeout, released the actual wait")
                done()
                lateDone = done
            }
            #expect(runs == 0 && inbox.pending == 0)
            #expect(!gate.didEscape, "main entry waited for the held display queue")
            gate.release.signal()
            let deliver = try #require(inbox.take())
            deliver()
            lateDone?()
            await WindowlessLayer.drain(renderer)
            #expect(runs == 1 && inbox.pending == 0)
            await backend.close()
        } catch { gate.release.signal(); await backend.close(); throw error }
    }

    @MainActor @Test func returningWithoutDoneAndCallingDoneLaterDoNotOverlap() async throws {
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL))
        let renderer = backend.renderer, inbox = RestMainInbox()
        let expirations = OSAllocatedUnfairLock(initialState: [Bool]())
        let view = view(renderer, inbox: inbox, waitEnded: { expired in
            expirations.withLock { $0.append(expired) }
        })
        let marker = DispatchSemaphore(value: 0), nestedMarker = DispatchSemaphore(value: 0)
        var trace: [String] = []
        var lateDone: (() -> Void)?
        do {
            view.whileDrawingRests { done in
                trace.append("entered")
                renderer.displayQueue.async { marker.signal() }
                #expect(marker.wait(timeout: .now() + .milliseconds(5)) == .timedOut)
                lateDone = done
                // Issue a nested rest before returning. No synchronous callback
                // and no overlap, including after the late done from this turn.
                view.whileDrawingRests { nestedDone in
                    trace.append("nested")
                    renderer.displayQueue.async { nestedMarker.signal() }
                    #expect(nestedMarker.wait(timeout: .now() + .milliseconds(5)) == .timedOut,
                            "late done from first work cannot end this acknowledged rest")
                    nestedDone()
                    #expect(nestedMarker.wait(timeout: .now() + 5) == .success)
                }
                #expect(trace == ["entered"])
                trace.append("return")
            }
            let initial = try #require(inbox.take())
            initial()
            #expect(marker.wait(timeout: .now() + 5) == .success)
            #expect(expirations.withLock { $0 } == [false],
                    "implicit return rather than deadline must release rest")
            let nested = try #require(inbox.take())
            // The nested queue gate is now acknowledged and active.
            lateDone?(); lateDone?()
            nested()
            await WindowlessLayer.drain(renderer)
            #expect(expirations.withLock { $0 } == [false, false])
            #expect(trace == ["entered", "return", "nested"])
            #expect(inbox.pending == 0)
            await backend.close()
        } catch { await backend.close(); throw error }
    }

    @MainActor @Test func threeLateAcknowledgementsReleaseTheQueueAndThirdStillRuns() async throws {
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL))
        let renderer = backend.renderer, inbox = RestMainInbox()
        let expirations = OSAllocatedUnfairLock(initialState: [Bool]())
        let view = view(renderer, inbox: inbox, limit: .milliseconds(10), waitEnded: { expired in
            expirations.withLock { $0.append(expired) }
        })
        var runs = 0
        do {
            view.whileDrawingRests { done in
                runs += 1
                #expect(Thread.isMainThread)
                done()
            }
            for attempt in 1...3 {
                let deliver = try #require(inbox.take(), "acknowledgement for attempt \(attempt)")
                // Withhold each actual acknowledgement until a marker *after*
                // the parked queue has overtaken it. No scheduling sleep.
                let marker = DispatchSemaphore(value: 0)
                renderer.displayQueue.async { marker.signal() }
                try #require(marker.wait(timeout: .now() + 5) == .success,
                             "queue did not leave timed-out rest \(attempt)")
                #expect(expirations.withLock { $0 } == Array(repeating: true, count: attempt))
                #expect(runs == 0)
                deliver()
                #expect(runs == (attempt == 3 ? 1 : 0), "exactly three attempts, then unguarded fallback")
            }
            await WindowlessLayer.drain(renderer)
            #expect(runs == 1 && inbox.pending == 0)
            await backend.close()
        } catch { await backend.close(); throw error }
    }

    @MainActor @Test func threeOverlappingCallsKeepOrderWhenFirstIsLate() async throws {
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL))
        let renderer = backend.renderer, inbox = RestMainInbox()
        let view = view(renderer, inbox: inbox)
        var runs: [Int] = []
        do {
            for i in 1...3 {
                view.whileDrawingRests { done in
                    runs.append(i)
                    done()
                }
            }
            let firstLate = try #require(inbox.take())
            let marker = DispatchSemaphore(value: 0)
            renderer.displayQueue.async { marker.signal() }
            try #require(marker.wait(timeout: .now() + 5) == .success)
            #expect(runs.isEmpty)
            firstLate()
            #expect(runs.isEmpty)
            for i in 1...3 {
                let next = try #require(inbox.take())
                next()
                #expect(runs == Array(1...i), "later call must not overtake a retried earlier call")
            }
            await WindowlessLayer.drain(renderer)
            #expect(inbox.pending == 0)
            await backend.close()
        } catch { await backend.close(); throw error }
    }

    @MainActor @Test func noDrawingRendererAndAlreadyStoppedRunInTheCall() async throws {
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .software))
        let softwareInbox = RestMainInbox()
        let software = view(backend.renderer, inbox: softwareInbox)
        var trace: [String] = []
        software.whileDrawingRests { done in
            #expect(Thread.isMainThread)
            trace.append("software")
            done(); done()
        }
        #expect(trace == ["software"] && softwareInbox.pending == 0)
        await backend.close()
        let openGL = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL))
        let inbox = RestMainInbox()
        let stopped = view(openGL.renderer, inbox: inbox)
        await openGL.close()
        stopped.whileDrawingRests { done in
            trace.append("stopped")
            done()
        }
        #expect(trace == ["software", "stopped"] && inbox.pending == 0)
    }

    @MainActor @Test func stoppingWhileSeveralWaitDeliversOlderWorkBeforeNewWork() async throws {
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL))
        let renderer = backend.renderer, inbox = RestMainInbox()
        let expirations = OSAllocatedUnfairLock(initialState: [Bool]())
        let view = view(renderer, inbox: inbox, waitEnded: { expired in
            expirations.withLock { $0.append(expired) }
        })
        var trace: [Int] = []
        do {
            view.whileDrawingRests { _ in trace.append(1) }
            view.whileDrawingRests { _ in trace.append(2) }
            let staleAcknowledgement = try #require(inbox.take())
            // Stop on the main thread while the first acknowledgement is held.
            // The queued barrier must not need that withheld main callback.
            renderer.stopDisplayUpdates()
            #expect(expirations.withLock { $0 } == [false],
                    "stop must signal the actual pending wait, not wait for timeout")
            view.whileDrawingRests { _ in trace.append(3) }
            staleAcknowledgement()
            // Stop's actual main-queue drain is not replaced by the inbox.
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { c.resume() }
            }
            #expect(trace == [1, 2, 3])
            #expect(inbox.pending == 0)
            view.whileDrawingRests { _ in trace.append(4) }
            #expect(trace == [1, 2, 3, 4], "subsequent stopped work runs synchronously")
            await backend.close()
        } catch { await backend.close(); throw error }
    }

    @MainActor @Test func stopDrainPopsWaitingWorkBeforeItEnqueuesAndStopsAgain() async throws {
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL))
        let renderer = backend.renderer, inbox = RestMainInbox()
        let view = view(renderer, inbox: inbox)
        var starts: [Int] = []
        var firstRuns = 0
        var nestedStopReturned = false
        do {
            view.whileDrawingRests { _ in
                starts.append(1)
                firstRuns += 1
                // Count a duplicate, but never recurse unboundedly on a broken drain.
                guard firstRuns == 1 else { return }
                view.whileDrawingRests { _ in starts.append(4) }
                renderer.stopDisplayUpdates()
                nestedStopReturned = true
            }
            view.whileDrawingRests { _ in starts.append(2) }
            view.whileDrawingRests { _ in starts.append(3) }

            // Withhold the first acknowledgement: no work can run, even if
            // its queue deadline expires. Stop, not a timing window, owns delivery.
            let stale = try #require(inbox.take())
            #expect(starts.isEmpty)
            renderer.stopDisplayUpdates()
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { c.resume() } // after the real stopped-list drain
            }
            let stoppedStarts = starts
            #expect(stoppedStarts == [1, 2, 3, 4])
            #expect(firstRuns == 1 && nestedStopReturned)
            stale()
            await WindowlessLayer.drain(renderer)
            #expect(starts == stoppedStarts && inbox.pending == 0)
            await backend.close()
        } catch { await backend.close(); throw error }
    }

    @MainActor @Test func liveSoftwareNestedWorkWaitsForOuterReturnButNotForTheNextTurn() async throws {
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .software))
        let inbox = RestMainInbox()
        let software = view(backend.renderer, inbox: inbox)
        var trace: [String] = []
        software.whileDrawingRests { _ in
            trace.append("outer entered")
            software.whileDrawingRests { _ in trace.append("inner") }
            trace.append("outer returning")
        }
        trace.append("entry returned")
        #expect(trace == ["outer entered", "outer returning", "inner", "entry returned"])
        #expect(inbox.pending == 0)
        await backend.close()
    }

    @MainActor @Test func stoppingDuringWorkReleasesItsRestBeforeTheSyncBarrier() async throws {
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL))
        let renderer = backend.renderer, inbox = RestMainInbox()
        let expirations = OSAllocatedUnfairLock(initialState: [Bool]())
        let view = view(renderer, inbox: inbox, waitEnded: { expired in
            expirations.withLock { $0.append(expired) }
        })
        var trace: [Int] = []
        do {
            view.whileDrawingRests { done in
                trace.append(1)
                let stopped = DispatchSemaphore(value: 0)
                // Concurrent stop before done; retain a rescue path in the test
                // so a broken early-release implementation cannot hang forever.
                DispatchQueue.global().async {
                    renderer.stopDisplayUpdates()
                    stopped.signal()
                }
                let promptly = stopped.wait(timeout: .now() + 5) == .success
                #expect(promptly)
                #expect(expirations.withLock { $0 } == [false],
                        "stop must signal the active rest before entering displayQueue.sync; not time out")
                done()
                if !promptly {
                    #expect(stopped.wait(timeout: .now() + 5) == .success)
                }
                renderer.stopDisplayUpdates() // done, close again, done
                done()
                trace.append(2)
                view.whileDrawingRests { _ in trace.append(3) }
            }
            let deliver = try #require(inbox.take())
            deliver()
            await backend.close()
            #expect(trace == [1, 2, 3])
            #expect(inbox.pending == 0)
        } catch { await backend.close(); throw error }
    }

    @MainActor @Test func doneCloseDoneInsideWorkCanReenterStopAndCannotRunTwice() async throws {
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL))
        let renderer = backend.renderer, inbox = RestMainInbox()
        let view = view(renderer, inbox: inbox)
        var trace: [String] = []
        do {
            view.whileDrawingRests { done in
                trace.append("work")
                done()
                // The real synchronous close barrier, entered from the main
                // transaction itself and reentered by a stopped nested call.
                renderer.stopDisplayUpdates()
                done()
                view.whileDrawingRests { nestedDone in
                    trace.append("nested")
                    renderer.stopDisplayUpdates()
                    nestedDone()
                }
                trace.append("returned")
            }
            let deliver = try #require(inbox.take())
            deliver()
            await backend.close()
            #expect(trace == ["work", "nested", "returned"] && inbox.pending == 0)
        } catch { await backend.close(); throw error }
    }

    @MainActor @Test func releasedViewLayerAndRendererCannotStrandTheCallersContinuation() async throws {
        var backend: MPVBackend? = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL))
        let inbox = RestMainInbox(), gate = RestQueueGate()
        let queue = try #require(backend?.renderer.displayQueue)
        weak var weakRenderer = backend?.renderer
        weak var weakView: MPVVideoView?
        weak var weakLayer: MPVVideoLayer?
        let caller = RestCallerReceipt()
        var runs = 0
        gate.park(on: queue)
        do {
            try #require(gate.entered.wait(timeout: .now() + 5) == .success)
            let workRan = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                caller.continuation = continuation
                autoreleasepool {
                    guard let renderer = backend?.renderer else { return }
                    let view = view(renderer, inbox: inbox)
                    weakView = view
                    weakLayer = view.videoLayer
                    view.whileDrawingRests { _ in
                        runs += 1
                        caller.finish(true)
                    }
                    detachBackingLayer(view)
                }
                retireDetachedTransactions()
                #expect(weakView == nil && weakLayer == nil,
                        "no pending queue closure should retain the view or layer")
                gate.release.signal()
                if let deliver = inbox.take() {
                    deliver()
                } else {
                    Issue.record("released view/layer lost dispatch of its work")
                }
                // Bounded negative-path rescue: a lost callback must fail rather
                // than leaking the checked continuation or hanging the test.
                caller.finish(false)
            }
            #expect(workRan && runs == 1)
            await backend?.close()
            backend = nil
            let drained = DispatchSemaphore(value: 0)
            queue.async { drained.signal() }
            try #require(drained.wait(timeout: .now() + 5) == .success)
            #expect(weakRenderer == nil, "completed rest must not keep renderer alive")
        } catch { gate.release.signal(); await backend?.close(); throw error }
    }

    @MainActor @Test func defaultDispatchDeliversWorkWhileTheRendererCanBeReleased() async throws {
        // Use the production main dispatcher here. No inbox owns the callback.
        var backend: MPVBackend? = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL))
        weak var weakRenderer = backend?.renderer
        let queue = try #require(backend?.renderer.displayQueue)
        let gate = RestQueueGate()
        weak var weakLayer: MPVVideoLayer?
        gate.park(on: queue)
        do {
            try #require(gate.entered.wait(timeout: .now() + 5) == .success)
        } catch { gate.release.signal(); await backend?.close(); throw error }
        let caller = RestCallerReceipt()
        var runs = 0
        let ran = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            caller.continuation = continuation
            autoreleasepool {
                guard let renderer = backend?.renderer else { return }
                let layer = MPVVideoLayer(renderer: renderer, environment: LayerTimeline().environment())
                let view = MPVVideoView(videoLayer: layer)
                weakLayer = layer
                view.whileDrawingRests { done in
                    #expect(Thread.isMainThread)
                    runs += 1
                    done()
                    caller.finish(true)
                }
                detachBackingLayer(view)
            }
            retireDetachedTransactions()
            #expect(weakLayer == nil, "windowless backing layer was actually released")
            gate.release.signal()
            backend = nil
            #expect(weakRenderer == nil, "no pending rest may retain the released renderer")
            // This is a deadlock escape for a missing acknowledgement, not a
            // success condition or an ordering proof.
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { caller.finish(false) }
        }
        #expect(ran && runs == 1)
        let drained = DispatchSemaphore(value: 0)
        queue.async { drained.signal() }
        try #require(drained.wait(timeout: .now() + 5) == .success)
        #expect(weakRenderer == nil, "retired renderer must not survive the delivered work")
    }

    @MainActor @Test func releasingRendererFromInsideRunningWorkDoesNotWaitForTheRest() async throws {
        var backend: MPVBackend? = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL))
        let inbox = RestMainInbox(), gate = RestQueueGate()
        let queue = try #require(backend?.renderer.displayQueue)
        weak var weakRenderer = backend?.renderer
        weak var weakLayer: MPVVideoLayer?
        let expirations = OSAllocatedUnfairLock(initialState: [Bool]())
        var runs = 0
        gate.park(on: queue)
        do {
            try #require(gate.entered.wait(timeout: .now() + 5) == .success)
        } catch { gate.release.signal(); await backend?.close(); throw error }
        autoreleasepool {
            guard let renderer = backend?.renderer else { return }
            let view = view(renderer, inbox: inbox, waitEnded: { expired in
                expirations.withLock { $0.append(expired) }
            })
            weakLayer = view.videoLayer
            view.whileDrawingRests { done in
                runs += 1
                backend = nil
                #expect(weakRenderer == nil)
                #expect(expirations.withLock { $0 } == [false],
                        "deinitialisation must signal a live rest before its sync barrier")
                done()
            }
            detachBackingLayer(view)
        }
        retireDetachedTransactions()
        #expect(weakLayer == nil)
        gate.release.signal()
        do {
            let deliver = try #require(inbox.take())
            deliver()
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                queue.async { c.resume() }
            }
            #expect(runs == 1 && weakRenderer == nil)
        } catch { gate.release.signal(); await backend?.close(); throw error }
    }

    @MainActor @Test func manyRequestsTwoPausedSizesAndDueAlarmCatchUpOnceAtLastSize() async throws {
        let movie = try await HEVCFixture.url()
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL))
        let renderer = backend.renderer, inbox = RestMainInbox(), timeline = LayerTimeline()
        let commits = OSAllocatedUnfairLock(initialState: [RestCommitGate]())
        let events = OSAllocatedUnfairLock(initialState: [String]())
        var environment = timeline.environment { layer, w, h in
            if WindowlessLayer.submit(layer, w, h) {
                events.withLock { $0.append("draw-\(w)x\(h)") }
                timeline.consumed()
            }
        }
        environment.afterCommit = { fire in
            let observer = RestCommitGate(fire)
            commits.withLock { $0.append(observer) }
            return observer
        }
        let layer = MPVVideoLayer(renderer: renderer, environment: environment,
                                  drawingRestDispatch: inbox.dispatch)
        renderer.setUpdateHandler(nil)
        let view = MPVVideoView(videoLayer: layer)
        do {
            try await backend.load(url: movie, autoplay: false)
            try await backend.waitUntilReady()
            layer.contentsScale = 1
            layer.bounds = CGRect(x: 0, y: 0, width: 80, height: 48)
            await WindowlessLayer.drain(renderer)
            commits.withLock { $0.last }?.deliver()
            await WindowlessLayer.drain(renderer)
            try #require(renderer.lastDrawSize == (80, 48), "real initial FBO presentation")
            timeline.resetRecords()
            events.withLock { $0.removeAll() }

            await renderer.observeNextAttributedSwap(id: UUID()) {
                events.withLock { $0.append("swap") }
            }
            timeline.frame(rawTarget: timeline.now + 50_000_000)
            layer.requestDisplay(force: true)
            await WindowlessLayer.drain(renderer)
            let alarm = try #require(timeline.alarms.last)
            #expect(timeline.draws.isEmpty && !alarm.cancelled)
            view.whileDrawingRests { _ in
                events.withLock { $0.append("work") }
                layer.bounds = CGRect(x: 0, y: 0, width: 120, height: 72)
                for _ in 0..<20 { layer.requestDisplay(force: true) }
                layer.bounds = CGRect(x: 0, y: 0, width: 144, height: 86)
                for _ in 0..<20 { layer.display() }
                commits.withLock { $0.last }?.deliver()
                timeline.advance(alarm.duration)
                alarm.deliver()
                #expect(timeline.draws.isEmpty, "no picture while main is still changing geometry")
                #expect(events.withLock { $0 } == ["work"])
            }
            let deliver = try #require(inbox.take())
            deliver()
            await WindowlessLayer.drain(renderer)
            #expect(timeline.draws == [LayerPixels(width: 144, height: 86)])
            #expect(renderer.lastDrawSize == (144, 86))
            #expect(events.withLock { $0 } == ["work", "draw-144x86", "swap"],
                    "first attributed swap stays ordered after the catching-up draw")

            timeline.frame(rawTarget: timeline.now)
            layer.requestDisplay(force: true)
            await WindowlessLayer.drain(renderer)
            #expect(timeline.draws.count == 2, "later requests still draw normally")
            #expect(events.withLock { $0 } == ["work", "draw-144x86", "swap", "draw-144x86"])

            // An alarm alone, with no force requests, must still run after a
            // rest. A lost/cancelled alarm cannot hide behind the earlier burst.
            timeline.resetRecords()
            timeline.frame(rawTarget: timeline.now + 40_000_000)
            layer.requestDisplay(force: true)
            await WindowlessLayer.drain(renderer)
            let alarmOnly = try #require(timeline.alarms.last)
            #expect(timeline.draws.isEmpty && !alarmOnly.cancelled)
            view.whileDrawingRests { _ in
                timeline.advance(alarmOnly.duration)
                alarmOnly.deliver()
                #expect(timeline.draws.isEmpty)
            }
            let resumeAlarm = try #require(inbox.take())
            resumeAlarm()
            await WindowlessLayer.drain(renderer)
            #expect(timeline.draws == [LayerPixels(width: 144, height: 86)])
            await backend.close()
        } catch { await backend.close(); throw error }
    }
}
