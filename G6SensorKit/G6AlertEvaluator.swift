//
//  G6AlertEvaluator.swift
//  G6SensorKit
//
//  Copyright © 2026 Nightscout Foundation. MIT License.
//
//  Decides which lifecycle alerts should currently be raised, and issues or
//  retracts them through LoopKit's alert pipeline.
//
//  G6Alert existed for some time with nothing calling it: the cases and copy
//  were defined, acknowledgements were handled, and no alert was ever
//  raised. This is the missing half.
//
//  Alert delivery is the host's responsibility. Loop routes these through
//  AlertManager; Trio routes them through TrioAlertManager on its dev
//  branch. Trio's older main branch discarded plugin alerts silently, so on
//  those builds none of this reaches the user.
//

import Foundation
import LoopKit
import G6SensorCore

extension G6CGMManager {

    /// A transmitter is called out this far ahead of its reported end of
    /// life, which is enough notice to order a replacement.
    static let transmitterExpiryWarning: TimeInterval = .hours(24 * 3)

    /// Sensor advance notice, matching the alert copy.
    static let sensorExpiryWarning: TimeInterval = .hours(24)
    static let sensorExpiryImminent: TimeInterval = .hours(2)

    /// Re-evaluates every lifecycle alert and raises or retracts as needed.
    /// Safe to call often — an alert already raised is not raised again.
    func evaluateAlerts() {
        // A stale calibration is reported as not applied now, not when a
        // connection finally dequeues it, which on a dead transmitter is
        // never.
        expireStaleCommands()

        // Passive mode: the Dexcom app alerts the user, so raise nothing here.
        guard !state.passiveModeEnabled else {
            reconcileAlerts(due: [], delayed: nil, undelivered: [])
            return
        }

        var due: Set<G6Alert> = []
        let now = Date()

        // Transmitter first: once it is done, no sensor can be started, so it
        // outranks anything about the current session.
        if state.isTransmitterExpired {
            due.insert(.transmitterExpired)
        } else if let expiration = state.transmitterExpirationDate,
                  expiration.timeIntervalSince(now) <= Self.transmitterExpiryWarning {
            due.insert(.transmitterExpiringSoon)
        }

        // Battery B is the cell that fails first. Only the lower of the two
        // thresholds is raised at a time, so the milder reminder does not sit
        // alongside the urgent one saying the same thing.
        if state.isBatteryVeryLow {
            due.insert(.transmitterBatteryVeryLow)
        } else if state.isBatteryLow {
            due.insert(.transmitterBatteryLow)
        }

        // A transmitter that will expire before another full session could
        // finish is worth flagging while the user still has time to order one.
        // Only meaningful once a session is running and both dates are known;
        // it is superseded by the expiry warnings above.
        if !state.isTransmitterExpired,
           !due.contains(.transmitterExpiringSoon),
           let transmitterExpiration = state.transmitterExpirationDate,
           let sensorExpiration = state.sensorExpirationDate,
           transmitterExpiration < sensorExpiration.addingTimeInterval(state.sensorLife) {
            due.insert(.lastSessionForTransmitter)
        }

        due.formUnion(sensorAlerts(now: now))

        // A flagged command still queued well past the usual connection gap.
        // Retracted once it goes out or is withdrawn.
        let delayed = CommandQueue(rawValues: state.pendingCommands).firstDelayed(now: now)
        if delayed != nil {
            due.insert(.commandDelayed)
        }

        // A flagged command that failed or expired, until the user has seen
        // the alert or the situation has resolved itself.
        let undelivered = state.outstandingUndeliveredCommands.filter { !$0.acknowledged }
        if !undelivered.isEmpty {
            due.insert(.commandFailed)
        }

        reconcileAlerts(due: due, delayed: delayed?.command, undelivered: undelivered)
    }

    private func sensorAlerts(now: Date) -> Set<G6Alert> {
        let condition = state.sensorCondition

        // A failed sensor needs replacing now. Its calibration and session
        // length no longer matter.
        guard condition != .failed else {
            return [.sensorFailed]
        }

        var due: Set<G6Alert> = []

        if let reading = state.latestReading, reading.calibrationState.needsCalibration {
            due.insert(.calibrationNeeded)
        }

        guard state.sensorStartDate != nil else {
            return due
        }

        if let expiration = state.sensorExpirationDate {
            let remaining = expiration.timeIntervalSince(now)
            if remaining <= 0 {
                due.insert(.sensorExpired)
            } else if remaining <= Self.sensorExpiryImminent {
                due.insert(.sensorExpiringImminently)
            } else if remaining <= Self.sensorExpiryWarning {
                due.insert(.sensorExpiringSoon)
            }
        }

        // Only while a session should be producing data; during warm-up, or
        // with no sensor, silence is expected. A temporary issue is only shown
        // as a status: it usually clears within a reading or two.
        if !state.isInWarmup, condition == .signalLoss {
            due.insert(.signalLoss)
        }
        return due
    }

    private func reconcileAlerts(due: Set<G6Alert>, delayed: Command?, undelivered: [UndeliveredCommand]) {
        // Read and replace in one step, so two evaluations running at once
        // cannot both issue the same alert.
        var previously: Set<G6Alert> = []
        lockedRaisedAlerts.mutate { raised in
            previously = raised
            raised = due
        }

        for alert in due.subtracting(previously) {
            log.default("Issuing alert: %{public}@", alert.rawValue)
            let issued = alert.alert(managerIdentifier: Self.pluginIdentifier, delayed: delayed, undelivered: undelivered)
            delegateForAlerts.notify { delegate in
                await delegate?.issueAlert(issued)
            }
        }

        for alert in previously.subtracting(due) {
            log.default("Retracting alert: %{public}@", alert.rawValue)
            let identifier = Alert.Identifier(
                managerIdentifier: Self.pluginIdentifier,
                alertIdentifier: alert.identifier
            )
            delegateForAlerts.notify { delegate in
                await delegate?.retractAlert(identifier: identifier)
            }
        }
    }
}
