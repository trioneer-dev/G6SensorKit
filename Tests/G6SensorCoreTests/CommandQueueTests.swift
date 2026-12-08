//
//  CommandQueueTests.swift
//  G6SensorKit
//
//  Copyright © 2026 Nightscout Foundation. MIT License.
//

import XCTest
@testable import G6SensorCore

class CommandQueueTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    func testEnqueueAppendsDistinctCommands() {
        var queue = CommandQueue()
        queue.enqueue(.startSensor(at: now, sensorCode: .none))
        queue.enqueue(.calibrateSensor(toMgDL: 120, at: now))

        XCTAssertEqual(queue.commands.count, 2)
    }

    func testEnqueueSupersedesSameKind() {
        var queue = CommandQueue()
        queue.enqueue(.startSensor(at: now, sensorCode: .none))
        queue.enqueue(.startSensor(at: now, sensorCode: .none))
        queue.enqueue(.calibrateSensor(toMgDL: 100, at: now))
        queue.enqueue(.calibrateSensor(toMgDL: 140, at: now))

        XCTAssertEqual(queue.commands.count, 2)
        guard case let .calibrateSensor(value, _) = queue.commands[1] else {
            return XCTFail("expected calibration")
        }
        XCTAssertEqual(value, 140)
    }

    func testEnqueueReturnsSupersededCount() {
        var queue = CommandQueue()
        queue.enqueue(.calibrateSensor(toMgDL: 100, at: now))
        queue.enqueue(.calibrateSensor(toMgDL: 110, at: now))
        // The 110 enqueue already superseded the 100 one, so a single queued
        // calibration remains for the 120 to replace.
        let superseded = queue.enqueue(.calibrateSensor(toMgDL: 120, at: now))
        XCTAssertEqual(superseded, 1)
        XCTAssertEqual(queue.commands.count, 1)
    }

    func testDequeueDropsStaleCalibrations() {
        var queue = CommandQueue()
        // 6 minutes old at dequeue time: beyond the 5-minute window.
        queue.enqueue(.calibrateSensor(toMgDL: 120, at: now.addingTimeInterval(-360)))
        queue.enqueue(.stopSensor(at: now))

        let (next, dropped) = queue.dequeue(now: now)

        XCTAssertEqual(dropped.count, 1)
        guard case .stopSensor? = next else {
            return XCTFail("expected stopSensor, got \(String(describing: next))")
        }
        XCTAssertTrue(queue.isEmpty)
    }

    func testDequeueKeepsFreshCalibration() {
        var queue = CommandQueue()
        queue.enqueue(.calibrateSensor(toMgDL: 120, at: now.addingTimeInterval(-60)))

        let (next, dropped) = queue.dequeue(now: now)

        XCTAssertTrue(dropped.isEmpty)
        guard case .calibrateSensor? = next else {
            return XCTFail("expected calibration, got \(String(describing: next))")
        }
    }

    func testDequeueEmptyReturnsNil() {
        var queue = CommandQueue()
        let (next, dropped) = queue.dequeue(now: now)
        XCTAssertNil(next)
        XCTAssertTrue(dropped.isEmpty)
    }

    func testRawValuesRoundTrip() {
        var queue = CommandQueue()
        queue.enqueue(.startSensor(at: now, sensorCode: SensorCode("5931") ?? .none))
        queue.enqueue(.calibrateSensor(toMgDL: 123.4, at: now))
        queue.enqueue(.resetTransmitter)

        let restored = CommandQueue(rawValues: queue.rawValues)
        XCTAssertEqual(restored, queue)
    }

    func testRawValuesDropMalformedEntries() {
        let queue = CommandQueue(rawValues: [["action": 99], [:]])
        XCTAssertTrue(queue.isEmpty)
    }

    // MARK: - Delivery tracking

    func testFlagAndQueuedAtSurviveRawValues() {
        var queue = CommandQueue()
        queue.enqueue(.stopSensor(at: now), notifyIfUndelivered: true, now: now)

        let restored = CommandQueue(rawValues: queue.rawValues)
        XCTAssertEqual(restored, queue)
        XCTAssertEqual(restored.entries.first?.notifyIfUndelivered, true)
        XCTAssertEqual(restored.entries.first?.queuedAt, now)
    }

    func testEntriesPersistedWithoutBookkeepingReadBackUnflagged() {
        let legacy = Command.stopSensor(at: now).rawValue
        let queue = CommandQueue(rawValues: [legacy])
        XCTAssertEqual(queue.entries.first?.notifyIfUndelivered, false)
        XCTAssertNil(queue.firstDelayed(now: now.addingTimeInterval(3600)))
    }

    func testFlaggedCommandIsDelayedOnlyAfterInterval() {
        var queue = CommandQueue()
        queue.enqueue(.stopSensor(at: now), notifyIfUndelivered: true, now: now)

        XCTAssertNil(queue.firstDelayed(now: now.addingTimeInterval(.minutes(14))))
        XCTAssertNotNil(queue.firstDelayed(now: now.addingTimeInterval(.minutes(16))))
    }

    func testUnflaggedCommandIsNeverDelayed() {
        var queue = CommandQueue()
        queue.enqueue(.startSensor(at: now, sensorCode: .none), now: now)
        XCTAssertNil(queue.firstDelayed(now: now.addingTimeInterval(.hours(2))))
    }

    func testDequeuedCommandIsGoneFromQueue() {
        // Nothing puts a sent command back: whether it lands or fails, the
        // queue no longer holds it.
        var queue = CommandQueue()
        queue.enqueue(.stopSensor(at: now), notifyIfUndelivered: true, now: now)

        let (entry, _) = queue.dequeueEntry(now: now)
        XCTAssertNotNil(entry)
        XCTAssertTrue(queue.isEmpty)
        XCTAssertNil(queue.dequeueEntry(now: now).next)
    }

    func testFlaggedCalibrationIsNeverRetried() {
        var queue = CommandQueue()
        queue.enqueue(.calibrateSensor(toMgDL: 120, at: now), notifyIfUndelivered: true, now: now)

        let (entry, dropped) = queue.dequeueEntry(now: now)
        XCTAssertTrue(dropped.isEmpty)
        guard case .calibrateSensor? = entry?.command else {
            return XCTFail("expected the calibration to be handed out once")
        }
        XCTAssertTrue(queue.isEmpty)
        XCTAssertNil(queue.dequeueEntry(now: now.addingTimeInterval(60)).next)
    }

    func testStaleFlaggedCalibrationIsReportedNotSent() {
        var queue = CommandQueue()
        let measured = now.addingTimeInterval(-360)
        queue.enqueue(.calibrateSensor(toMgDL: 120, at: measured), notifyIfUndelivered: true, now: measured)

        let (next, dropped) = queue.dequeueEntry(now: now)

        XCTAssertNil(next)
        XCTAssertEqual(dropped.count, 1)
        XCTAssertEqual(dropped.first?.notifyIfUndelivered, true)
        XCTAssertTrue(queue.isEmpty)
    }

    func testUndeliveredCommandSurvivesRawValue() {
        let entry = QueuedCommand(.calibrateSensor(toMgDL: 120, at: now), queuedAt: now, notifyIfUndelivered: true)
        let undelivered = UndeliveredCommand(entry: entry, reason: .expired, date: now, acknowledged: true)

        XCTAssertEqual(UndeliveredCommand(rawValue: undelivered.rawValue), undelivered)
    }

    func testRemoveTakesThatCommandNotTheHead() {
        // A queue restored from older state can hold a command ahead of the
        // one just queued; removing the new one must leave it in place.
        let calibration = Command.calibrateSensor(toMgDL: 120, at: now)
        let start = Command.startSensor(at: now, sensorCode: .none)
        var queue = CommandQueue([calibration, start])

        XCTAssertTrue(queue.remove(start))
        XCTAssertEqual(queue.commands, [calibration])
        XCTAssertFalse(queue.remove(start))
        XCTAssertEqual(queue.commands, [calibration])
    }

    func testRemoveStaleTakesOnlyStaleCalibrations() {
        let stop = Command.stopSensor(at: now)
        let stale = Command.calibrateSensor(toMgDL: 120, at: now.addingTimeInterval(-.minutes(6)))
        let fresh = Command.calibrateSensor(toMgDL: 130, at: now.addingTimeInterval(-.minutes(1)))
        var queue = CommandQueue([QueuedCommand(stale, queuedAt: now), QueuedCommand(stop, queuedAt: now)])

        XCTAssertEqual(queue.removeStale(now: now).map(\.command), [stale])
        XCTAssertEqual(queue.commands, [stop])

        queue = CommandQueue([fresh])
        XCTAssertTrue(queue.removeStale(now: now).isEmpty)
        XCTAssertEqual(queue.commands, [fresh])
    }

    func testStaleCalibrationIsNeverReportedAsDelayed() {
        // Flagged and waiting past the delay threshold, but past the stale
        // window too: it will be dropped, not sent, so "it is sent as soon
        // as the transmitter connects" would be wrong.
        let queuedAt = now.addingTimeInterval(-.minutes(20))
        let calibration = Command.calibrateSensor(toMgDL: 120, at: queuedAt)
        let queue = CommandQueue([QueuedCommand(calibration, queuedAt: queuedAt, notifyIfUndelivered: true)])

        XCTAssertNil(queue.firstDelayed(now: now))
    }

    func testClockSetBackCountsAsWaited() {
        // Queued and measured an hour "ahead" of now: the clock was set back.
        let ahead = now.addingTimeInterval(.hours(1))
        let calibration = QueuedCommand(.calibrateSensor(toMgDL: 120, at: ahead), queuedAt: ahead, notifyIfUndelivered: true)
        let stop = QueuedCommand(.stopSensor(at: ahead), queuedAt: ahead, notifyIfUndelivered: true)

        XCTAssertTrue(calibration.isStale(now: now))
        XCTAssertTrue(stop.isDelayed(now: now))
    }

    func testSmallClockCorrectionKeepsAFreshCalibration() {
        let justAhead = now.addingTimeInterval(30)
        let calibration = QueuedCommand(.calibrateSensor(toMgDL: 120, at: justAhead), queuedAt: justAhead, notifyIfUndelivered: true)

        XCTAssertFalse(calibration.isStale(now: now))
        XCTAssertFalse(calibration.isDelayed(now: now))
    }
}
