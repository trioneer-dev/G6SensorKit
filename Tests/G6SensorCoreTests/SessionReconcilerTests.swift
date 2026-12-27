//
//  SessionReconcilerTests.swift
//  G6SensorKit
//
//  Copyright © 2026 Nightscout Foundation. MIT License.
//

import XCTest
@testable import G6SensorCore

class SessionReconcilerTests: XCTestCase {
    private let activation = Date(timeIntervalSince1970: 1_790_000_000)

    private func at(_ seconds: TimeInterval) -> Date {
        activation.addingTimeInterval(seconds)
    }

    func testFirstReadingReportsTransmitterAndSensorStart() {
        let transition = SessionReconciler.transition(
            previousTransmitterStart: nil,
            previousSensorStart: nil,
            activation: activation,
            sessionStart: at(86400)
        )
        XCTAssertEqual(transition, SessionTransition(transmitterStarted: true, sensorStarted: true))
    }

    func testSameSessionReportsNothing() {
        let transition = SessionReconciler.transition(
            previousTransmitterStart: activation,
            previousSensorStart: at(86400),
            activation: at(1),
            sessionStart: at(86401)
        )
        XCTAssertEqual(transition, SessionTransition())
    }

    func testNewSensorReportsStart() {
        let transition = SessionReconciler.transition(
            previousTransmitterStart: activation,
            previousSensorStart: at(86400),
            activation: activation,
            sessionStart: at(86400 * 11)
        )
        XCTAssertEqual(transition, SessionTransition(sensorStarted: true))
    }

    func testNewSensorStartedLongAgoStillReportsStart() {
        // A swap noticed hours late, e.g. the phone was off, is still a new sensor.
        let transition = SessionReconciler.transition(
            previousTransmitterStart: activation,
            previousSensorStart: at(0),
            activation: activation,
            sessionStart: at(-86400 * 5)
        )
        XCTAssertTrue(transition.sensorStarted)
    }

    func testStoppedSessionReportsEnd() {
        let transition = SessionReconciler.transition(
            previousTransmitterStart: activation,
            previousSensorStart: at(86400),
            activation: activation,
            sessionStart: nil
        )
        XCTAssertEqual(transition, SessionTransition(sensorEnded: true))
    }

    func testNoSessionBeforeOrAfterReportsNothing() {
        let transition = SessionReconciler.transition(
            previousTransmitterStart: activation,
            previousSensorStart: nil,
            activation: activation,
            sessionStart: nil
        )
        XCTAssertEqual(transition, SessionTransition())
    }

    func testDriftedActivationKeepsTheSession() {
        // The session is fixed in transmitter time: an activation estimate 40 s
        // later moves its start by 40 s too, which is beyond the tolerance.
        let transition = SessionReconciler.transition(
            previousTransmitterStart: activation,
            previousSensorStart: at(86400),
            activation: at(40),
            sessionStart: at(86440)
        )
        XCTAssertFalse(transition.sensorStarted)
        XCTAssertFalse(transition.sensorEnded)
    }

    // MARK: - Sensor code

    private func keepsCode(
        sessionStart: Date?,
        _ state: CalibrationState.State,
        startJustSent: Bool = false,
        replacedKnownSession: Bool = false,
        isPassive: Bool = false
    ) -> Bool {
        SessionReconciler.keepsSensorCode(
            sessionStart: sessionStart,
            state: .known(state),
            startJustSent: startJustSent,
            replacedKnownSession: replacedKnownSession,
            isPassive: isPassive
        )
    }

    func testCodeIsKeptInTheConnectionThatSentTheStart() {
        // The code was dropped here, and settings then showed "Not used". The
        // reading can predate the start and still show the state before it.
        for state: CalibrationState.State in [.warmup, .stopped, .ok, .sessionFailure15] {
            XCTAssertTrue(keepsCode(sessionStart: nil, state, startJustSent: true), "\(state)")
        }
    }

    func testCodeIsKeptInWarmupWithoutAStartTime() {
        XCTAssertTrue(keepsCode(sessionStart: nil, .warmup))
    }

    func testCodeIsKeptWhileTheSessionRuns() {
        XCTAssertTrue(keepsCode(sessionStart: at(86400), .warmup))
        XCTAssertTrue(keepsCode(sessionStart: at(86400), .ok))
        XCTAssertTrue(keepsCode(sessionStart: at(86400), .ok, isPassive: true))
    }

    func testCodeIsClearedWithoutASession() {
        let ended: [CalibrationState.State] = [
            .stopped, .ok, .sensorFailure11, .sensorFailure12,
            .sessionFailure15, .sessionFailure16, .sessionFailure17
        ]
        for state in ended {
            XCTAssertFalse(keepsCode(sessionStart: nil, state), "\(state)")
            XCTAssertFalse(keepsCode(sessionStart: nil, state, isPassive: true), "\(state)")
        }
    }

    func testCodeIsClearedWhenTheDexcomAppStartsASensor() {
        // Passive mode: the code can only be an earlier sensor's.
        XCTAssertFalse(keepsCode(sessionStart: nil, .warmup, isPassive: true))
        XCTAssertFalse(keepsCode(sessionStart: nil, .warmup, startJustSent: true, isPassive: true))
        XCTAssertFalse(keepsCode(sessionStart: at(86400 * 11), .warmup, replacedKnownSession: true, isPassive: true))
    }

    // MARK: - Replay of a real log

    /// The fixture reproduces the bug: before rebasing, the first reading's
    /// start was 24 s off the migrated one and was reported as a new sensor.
    func testLogFixtureReproducesTheMigrationMismatch() {
        let fixture = PassiveSessionLogFixture.self
        let firstActivation = fixture.activation(second: fixture.clockReads[0].activationSecond)
        let firstStart = firstActivation.addingTimeInterval(fixture.sessionStartOffset)
        XCTAssertGreaterThan(abs(firstStart.timeIntervalSince(fixture.migratedSensorStart)), SessionReconciler.tolerance)
    }

    /// Replays every clock read from the log the way `G6CGMManager` handles
    /// them: rebase on the clock read, then reconcile the reading that follows.
    func testLoggedSessionAfterMigrationReportsNoEvents() {
        let fixture = PassiveSessionLogFixture.self
        var transmitterStart: Date? = fixture.migratedActivation
        var sensorStart: Date? = fixture.migratedSensorStart
        var transitions: [SessionTransition] = []

        for read in fixture.clockReads {
            let activation = fixture.activation(second: read.activationSecond)

            // didReadTransmitterTime
            sensorStart = SessionReconciler.rebase(sessionStart: sensorStart, from: transmitterStart, to: activation)
            transmitterStart = activation

            // didRead glucose
            let sessionStart = activation.addingTimeInterval(fixture.sessionStartOffset)
            transitions.append(SessionReconciler.transition(
                previousTransmitterStart: transmitterStart,
                previousSensorStart: sensorStart,
                activation: activation,
                sessionStart: sessionStart
            ))
            sensorStart = sessionStart
        }

        XCTAssertEqual(transitions.count, 128)
        for (read, transition) in zip(fixture.clockReads, transitions) {
            XCTAssertEqual(transition, SessionTransition(), "unexpected event at \(read.loggedAt)")
        }
        XCTAssertEqual(transmitterStart, fixture.finalActivation)
        XCTAssertEqual(sensorStart, fixture.finalSensorStart)
    }

    /// Without the clock-read rebase, the same replay still settles the
    /// session: the reconciler moves the migrated start itself.
    func testLoggedSessionWithoutClockReadRebaseReportsNoEvents() {
        let fixture = PassiveSessionLogFixture.self
        var transmitterStart: Date? = fixture.migratedActivation
        var sensorStart: Date? = fixture.migratedSensorStart

        for read in fixture.clockReads {
            let activation = fixture.activation(second: read.activationSecond)
            let sessionStart = activation.addingTimeInterval(fixture.sessionStartOffset)
            let transition = SessionReconciler.transition(
                previousTransmitterStart: transmitterStart,
                previousSensorStart: sensorStart,
                activation: activation,
                sessionStart: sessionStart
            )
            XCTAssertFalse(transition.sensorStarted, "spurious sensor start at \(read.loggedAt)")
            XCTAssertFalse(transition.sensorEnded, "spurious sensor end at \(read.loggedAt)")
            transmitterStart = activation
            sensorStart = sessionStart
        }
    }

    func testRebaseWithoutStartOrActivation() {
        XCTAssertNil(SessionReconciler.rebase(sessionStart: nil, from: activation, to: at(10)))
        XCTAssertEqual(SessionReconciler.rebase(sessionStart: at(5), from: nil, to: at(10)), at(5))
    }
}
