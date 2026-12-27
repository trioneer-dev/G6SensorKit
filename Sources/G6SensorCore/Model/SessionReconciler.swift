//
//  SessionReconciler.swift
//  G6SensorKit
//
//  Copyright © 2026 Nightscout Foundation. MIT License.
//

import Foundation

/// The lifecycle events one reading implies.
public struct SessionTransition: Equatable {
    public var transmitterStarted = false
    public var sensorStarted = false
    public var sensorEnded = false

    public init(transmitterStarted: Bool = false, sensorStarted: Bool = false, sensorEnded: Bool = false) {
        self.transmitterStarted = transmitterStarted
        self.sensorStarted = sensorStarted
        self.sensorEnded = sensorEnded
    }
}

/// Decides whether a reading belongs to the known session. The session start is
/// fixed in transmitter time, but the activation date is a drifting estimate,
/// so a stored start moves with the activation before it is compared.
public enum SessionReconciler {
    /// Start dates further apart than this are different sessions (xDrip's window).
    public static let tolerance: TimeInterval = 15

    /// `sessionStart` with its offset from activation kept, against a new activation estimate.
    public static func rebase(sessionStart: Date?, from oldActivation: Date?, to newActivation: Date) -> Date? {
        guard let sessionStart = sessionStart, let oldActivation = oldActivation else {
            return sessionStart
        }
        return sessionStart.addingTimeInterval(newActivation.timeIntervalSince(oldActivation))
    }

    /// Whether a stored sensor code still belongs to the session a reading shows.
    ///
    /// The connection that sends a start reads the time before it, and its
    /// glucose reading can be one taken before it too. Neither says anything
    /// about the new session, so the next connection decides. A direct-mode
    /// warm-up without a start time is also the session the code was entered for.
    /// In passive mode the Dexcom app starts sensors, so a code left from
    /// direct mode does not belong to a new session.
    public static func keepsSensorCode(
        sessionStart: Date?,
        state: CalibrationState,
        startJustSent: Bool,
        replacedKnownSession: Bool,
        isPassive: Bool
    ) -> Bool {
        if isPassive {
            return sessionStart != nil && !replacedKnownSession
        }
        return sessionStart != nil || startJustSent || state.isInWarmup
    }

    public static func transition(
        previousTransmitterStart: Date?,
        previousSensorStart: Date?,
        activation: Date,
        sessionStart: Date?
    ) -> SessionTransition {
        var transition = SessionTransition()

        if let previous = previousTransmitterStart {
            transition.transmitterStarted = abs(previous.timeIntervalSince(activation)) > tolerance
        } else {
            transition.transmitterStarted = true
        }

        let knownStart = rebase(sessionStart: previousSensorStart, from: previousTransmitterStart, to: activation)
        if let sessionStart = sessionStart {
            if let knownStart = knownStart {
                transition.sensorStarted = abs(knownStart.timeIntervalSince(sessionStart)) > tolerance
            } else {
                transition.sensorStarted = true
            }
        } else {
            transition.sensorEnded = knownStart != nil
        }

        return transition
    }
}
