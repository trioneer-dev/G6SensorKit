//
//  SensorCondition.swift
//  G6SensorKit
//
//  Copyright © 2026 Nightscout Foundation. MIT License.
//

import Foundation

/// What is wrong with a running sensor. One at a time, most important first:
/// a failure is final, and without a signal the last reported issue is old news.
public enum SensorCondition: CaseIterable {
    case failed
    case signalLoss
    case temporaryIssue

    public static let signalLossInterval: TimeInterval = .minutes(20)

    /// - Parameters:
    ///   - state: the state the transmitter last reported.
    ///   - stateDate: when it did, with a usable reading or not.
    ///   - latestReadingDate: the last usable reading.
    /// - Returns: nil when nothing is wrong, or nothing is known yet.
    public static func current(
        state: CalibrationState?,
        stateDate: Date?,
        latestReadingDate: Date?,
        now: Date = Date()
    ) -> SensorCondition? {
        if state?.isSensorFailed == true {
            return .failed
        }
        if let lastContact = [stateDate, latestReadingDate].compactMap({ $0 }).max(), isOverdue(lastContact, now: now) {
            return .signalLoss
        }
        if state?.hasTemporaryIssue == true {
            return .temporaryIssue
        }
        // The transmitter gets through, but nothing it reports explains the
        // missing readings.
        if let latestReadingDate = latestReadingDate, isOverdue(latestReadingDate, now: now) {
            return .signalLoss
        }
        return nil
    }

    private static func isOverdue(_ date: Date, now: Date) -> Bool {
        return now.timeIntervalSince(date) > signalLossInterval
    }
}
