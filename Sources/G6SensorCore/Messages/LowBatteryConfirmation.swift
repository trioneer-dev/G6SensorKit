//
//  LowBatteryConfirmation.swift
//  G6SensorKit
//
//  Copyright © 2026 Nightscout Foundation. MIT License.
//

import Foundation

/// Holds back a low battery read until a second, recent read confirms it.
///
/// After wake-up the transmitter reports 0 mV, then jumps straight to a real
/// value. Whether that first value can sit below the settled voltage is
/// unknown, so a low read only counts once the next read is low too.
public struct LowBatteryConfirmation {
    /// A pending read older than this no longer confirms anything: about two
    /// 5-minute cycles, so one missed read still confirms.
    public static let maxPendingAge: TimeInterval = 15 * 60

    private var pendingDate: Date?

    public init() {}

    /// Whether `message`, read at `date`, should be stored now. Returns false
    /// for a first low read; the caller asks for another read.
    public mutating func shouldStore(_ message: BatteryStatusRxMessage, at date: Date) -> Bool {
        guard message.needsConfirmation else {
            pendingDate = nil
            return true
        }

        if let pending = pendingDate,
           date >= pending,
           date.timeIntervalSince(pending) <= Self.maxPendingAge {
            pendingDate = nil
            return true
        }

        // First low read, or the previous one is stale: start over.
        pendingDate = date
        return false
    }

    /// Forgets a pending read, e.g. when the transmitter is replaced.
    public mutating func reset() {
        pendingDate = nil
    }
}
