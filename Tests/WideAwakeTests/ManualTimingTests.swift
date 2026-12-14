import Foundation
import XCTest
@testable import WideAwake

@MainActor final class ManualTimingTests: XCTestCase {
    func testOffDuringInitialObservationInvalidatesStart() async throws {
        let h = Harness(now: Date())
        defer { h.home.destroy() }
        let manager = h.makeManager()
        let controller = ManualLidSession(manager: manager)
        let gate = AsyncGate()
        h.guardFake.readGate = gate
        let choose = Task { await controller.choose(1) }
        await gate.waitUntilStarted()
        let stop = Task { await controller.stop() }
        await settleQueuedRequests()
        await gate.open()
        await choose.value
        await stop.value

        XCTAssertEqual(controller.phase, .idle)
        XCTAssertFalse(manager.isActive)
        XCTAssertFalse(h.guardFake.sleepDisabled)
        XCTAssertFalse(h.guardFake.calls.contains("disablesleep 1"))
        XCTAssertNil(try h.store.loadSession())
        XCTAssertFalse(try h.store.loadState()?.isDirty ?? false)
        await controller.stop()
    }

    func testCloseWhilePreparingDoesNotKeepTheArmingWindow() async throws {
        for gateName in ["observation", "agent", "hold"] {
            let h = Harness(now: Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded()))
            defer { h.home.destroy() }
            let manager = h.makeManager()
            let controller = ManualLidSession(manager: manager)
            let gate = AsyncGate()
            switch gateName {
            case "observation": h.guardFake.readGate = gate
            case "agent": h.backstop.armGate = gate
            default: h.guardFake.sleepGate = gate
            }
            let choose = Task { await controller.choose(1) }
            await gate.waitUntilStarted()
            let closedAt = h.clock.now
            let close = Task { await controller.lidChanged(true) }
            await settleQueuedRequests()
            h.clock.advance(42)
            await gate.open()
            await choose.value
            await close.value

            XCTAssertEqual(controller.phase, .running, gateName)
            let expected = closedAt.addingTimeInterval(900)
            XCTAssertEqual(manager.session?.endsAt, expected, gateName)
            XCTAssertEqual(try h.store.loadSession()?.endsAt, expected, gateName)
            XCTAssertEqual(manager.scheduledDeadline, expected, gateName)
            XCTAssertEqual(h.guardFake.calls.filter { $0 == "disablesleep 1" }.count, 1)
            await controller.lidChanged(false)
            XCTAssertFalse(h.guardFake.sleepDisabled)
        }
    }

    func testDeadlineIncludesAgentDelay() async throws {
        for pause: TimeInterval in [47, 899, 900, 1200] {
            let h = Harness(now: Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded()))
            defer { h.home.destroy() }
            let manager = h.makeManager()
            let controller = ManualLidSession(manager: manager)
            await controller.choose(1)
            XCTAssertEqual(controller.phase, .ready)
            let closedAt = h.clock.now
            let gate = AsyncGate()
            h.backstop.armGate = gate
            let close = Task { await controller.lidChanged(true) }
            await gate.waitUntilStarted()
            h.clock.advance(pause)
            await gate.open()
            await close.value
            if pause >= 900 {
                XCTAssertFalse(manager.isActive)
                XCTAssertFalse(h.guardFake.sleepDisabled)
                XCTAssertEqual(controller.steps, 0)
                XCTAssertNil(try h.store.loadSession())
            } else {
                XCTAssertEqual(controller.phase, .running)
                XCTAssertEqual(manager.scheduledDeadline, closedAt.addingTimeInterval(900))
                XCTAssertEqual(manager.session?.remaining(at: h.clock.now), 900 - pause)
            }
            await controller.lidChanged(false)
        }
    }

    func testReopenWinsWhileClosingDuringSelection() async throws {
        for reselection in [false, true] {
            let h = Harness(now: Date())
            defer { h.home.destroy() }
            let manager = h.makeManager()
            let controller = ManualLidSession(manager: manager)
            if reselection { await controller.choose(2) }
            let gate = AsyncGate()
            h.backstop.armGate = gate
            let selecting = Task { await controller.choose(1) }
            await gate.waitUntilStarted()
            await controller.lidChanged(true)
            XCTAssertEqual(controller.phase, .confirming)
            let reopening = Task { await controller.lidChanged(false) }
            await settleQueuedRequests()
            await gate.open()
            await selecting.value
            await reopening.value

            XCTAssertFalse(manager.isActive)
            XCTAssertFalse(h.guardFake.sleepDisabled)
            XCTAssertNil(manager.scheduledDeadline)
            XCTAssertNil(try h.store.loadSession())
            XCTAssertEqual(controller.phase, .idle)
            XCTAssertEqual(controller.steps, 0)
            await controller.choose(3)
            XCTAssertEqual(controller.phase, .ready)
            await controller.stop()
        }
    }

    func testCloseDuringReselectionUsesTheNewIntervalOnce() async {
        let h = Harness(now: Date())
        defer { h.home.destroy() }
        let manager = h.makeManager()
        let controller = ManualLidSession(manager: manager)
        await controller.choose(2)
        let gate = AsyncGate()
        h.backstop.armGate = gate
        let selecting = Task { await controller.choose(1) }
        await gate.waitUntilStarted()
        await controller.lidChanged(true)
        h.clock.advance(45)
        await controller.lidChanged(true)
        await gate.open()
        await selecting.value
        XCTAssertEqual(controller.phase, .running)
        XCTAssertEqual(manager.session?.remaining(at: h.clock.now), 855)
        XCTAssertEqual(h.guardFake.calls.filter { $0 == "disablesleep 1" }.count, 1)
        await controller.lidChanged(false)
        XCTAssertFalse(h.guardFake.sleepDisabled)
    }

    func testExpiredCloseNeverAcquiresANewHold() async throws {
        for delay: TimeInterval in [900, 1200] {
            for observing in [false, true] {
                let h = Harness(now: Date())
                defer { h.home.destroy() }
                var previous = RuntimeState()
                previous.lowPowerSetByUs = true
                try h.store.saveState(previous)
                h.guardFake.lowPowerOn = true
                let manager = h.makeManager()
                let controller = ManualLidSession(manager: manager)
                let gate = AsyncGate()
                if observing { h.guardFake.readGate = gate } else { h.backstop.armGate = gate }
                let selecting = Task { await controller.choose(1) }
                await gate.waitUntilStarted()
                await controller.lidChanged(true)
                h.clock.advance(delay)
                await gate.open()
                await selecting.value

                XCTAssertFalse(h.guardFake.calls.contains("disablesleep 1"))
                XCTAssertTrue(h.guardFake.lowPowerOn)
                XCTAssertEqual(controller.steps, 0)
                XCTAssertNil(manager.scheduledDeadline)
                XCTAssertNil(try h.store.loadSession())
                XCTAssertEqual(try h.store.loadState(), previous)
            }
        }
    }

    func testAlreadyStartedHoldIsRecoveredEvenWhenSelectedIntervalElapsed() async throws {
        for failure in [false, true] {
            let h = Harness(now: Date())
            defer { h.home.destroy() }
            let manager = h.makeManager()
            let controller = ManualLidSession(manager: manager)
            let gate = AsyncGate()
            h.guardFake.sleepGate = gate
            if failure { h.guardFake.throwOn = ["disablesleep 0"] }
            let selecting = Task { await controller.choose(1) }
            await gate.waitUntilStarted()
            await controller.lidChanged(true)
            h.clock.advance(1200)
            await gate.open()
            await selecting.value
            XCTAssertEqual(controller.needsRecovery, failure)
            XCTAssertEqual(h.guardFake.sleepDisabled, failure)
            XCTAssertEqual(try h.store.loadState()?.sleepDisabledByUs, failure)
            h.guardFake.throwOn = []
            await controller.stop()
            XCTAssertFalse(h.guardFake.sleepDisabled)
        }
    }

    func testObserverTimestampPrecedesTheTaskHandoff() async {
        for reopen in [false, true] {
            let h = Harness(now: Date())
            defer { h.home.destroy() }
            let manager = h.makeManager()
            let controller = ManualLidSession(manager: manager)
            await controller.choose(1)
            let observed = h.clock.now
            let delivery = controller.receiveLidChange(true)
            // The controller is on the main actor. Neither task can run until we yield.
            h.clock.advance(47)
            let cancel = reopen ? controller.receiveLidChange(false) : nil
            await delivery?.value
            await cancel?.value
            if reopen {
                XCTAssertEqual(controller.phase, .idle)
                XCTAssertFalse(h.guardFake.sleepDisabled)
                XCTAssertNil(manager.scheduledDeadline)
            } else {
                XCTAssertEqual(controller.phase, .running)
                XCTAssertEqual(manager.scheduledDeadline, observed.addingTimeInterval(900))
                XCTAssertEqual(manager.session?.remaining(at: h.clock.now), 853)
                await controller.lidChanged(false)
            }
        }
    }
}
