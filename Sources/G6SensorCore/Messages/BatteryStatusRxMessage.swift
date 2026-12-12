//
//  BatteryStatusRxMessage.swift
//  G6SensorKit
//
//  Copyright © 2026 Nightscout Foundation. MIT License.
//
//  Byte layout is a protocol fact (opcode 0x23): status, two battery
//  voltages, resistance, runtime and temperature, CRC-terminated. Short
//  (10-byte) frames from older firmware omit runtime and temperature.
//

import Foundation

public struct BatteryStatusRxMessage: TransmitterRxMessage {
    /// Floor in hundredths of a volt (180 = 1.80 V, near the BLE SoC brown-out).
    /// Lower values (such as 0 mV on wake-up) are unmeasured, not a dead battery.
    ///
    /// Ramp-up after wake: the transmitter reports 0 mV for a few reads, then
    /// jumps straight to a real value (e.g. 0, 0, 0, 2700 mV at 5-minute
    /// intervals), never through intermediate values. This floor skips the
    /// zeros; whether the first real value can sit below the settled
    /// voltage is unknown, so low reads are confirmed (see below).
    public static let minimumPlausibleVoltage: UInt16 = 180

    /// Below this (hundredths of a volt, 280 = 2.80 V), a read is confirmed by
    /// a second one before it is trusted, in case the first real value after
    /// wake-up is low. Sits above the low (2.75 V) and very-low (2.70 V) levels.
    public static let confirmBelowVoltage: UInt16 = 280

    public let status: UInt8

    /// Battery A voltage in hundredths of a volt (e.g. 316 = 3.16 V)
    public let voltageA: UInt16

    /// Battery B voltage in hundredths of a volt
    public let voltageB: UInt16

    /// Internal resistance; scale unconfirmed
    public let resist: UInt16

    /// Runtime in days; nil when the firmware doesn't report it
    public let runtime: Int?

    /// Temperature in °C; nil when the firmware doesn't report it
    public let temperature: Int?

    /// Whether both reported voltages are physically plausible for a
    /// transmitter that just answered a BLE request.
    public var hasPlausibleVoltage: Bool {
        return voltageA >= Self.minimumPlausibleVoltage && voltageB >= Self.minimumPlausibleVoltage
    }

    /// Whether this plausible read is low enough to need a second read
    /// before it is stored. Battery B gives out first.
    public var needsConfirmation: Bool {
        return hasPlausibleVoltage && voltageB < Self.confirmBelowVoltage
    }

    public init?(data: Data) {
        guard data.count >= 10,
            data.isCRCValid,
            data.starts(with: .batteryStatusRx)
        else {
            return nil
        }

        status = data[1]
        voltageA = data[2..<4].toInt()
        voltageB = data[4..<6].toInt()
        resist = data[6..<8].toInt()

        if data.count >= 12 {
            runtime = Int(data[8])
            temperature = Int(data[9])
        } else {
            runtime = nil
            temperature = nil
        }
    }
}
