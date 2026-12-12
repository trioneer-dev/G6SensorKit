//
//  BatteryStatusRxMessageTests.swift
//  G6SensorKit
//
//  Copyright © 2026 Nightscout Foundation. MIT License.
//
//  Full-frame fixture is the wire sample documented alongside
//  BatteryStatusTxMessage.
//

import XCTest
@testable import G6SensorCore

class BatteryStatusRxMessageTests: XCTestCase {
    func testFullMessage() {
        let data = Data(hexadecimalString: "23003c012f01cd021f247bae")!
        let message = BatteryStatusRxMessage(data: data)!

        XCTAssertEqual(0, message.status)
        XCTAssertEqual(316, message.voltageA)
        XCTAssertEqual(303, message.voltageB)
        XCTAssertEqual(717, message.resist)
        XCTAssertEqual(31, message.runtime)
        XCTAssertEqual(36, message.temperature)
    }

    func testShortMessageOmitsRuntimeAndTemperature() {
        // 10-byte frame from older firmware: no runtime/temperature bytes.
        let data = Data(hexadecimalString: "23003c012f01cd02")!.appendingCRC()
        XCTAssertEqual(10, data.count)
        let message = BatteryStatusRxMessage(data: data)!

        XCTAssertEqual(316, message.voltageA)
        XCTAssertEqual(303, message.voltageB)
        XCTAssertEqual(717, message.resist)
        XCTAssertNil(message.runtime)
        XCTAssertNil(message.temperature)
    }

    func testInvalidCRCReturnsNil() {
        var data = Data(hexadecimalString: "23003c012f01cd021f247bae")!
        data[data.count - 1] ^= 0xff
        XCTAssertNil(BatteryStatusRxMessage(data: data))
    }

    func testWrongOpcodeReturnsNil() {
        let data = Data(hexadecimalString: "22003c012f01cd02")!.appendingCRC()
        XCTAssertNil(BatteryStatusRxMessage(data: data))
    }

    private func batteryMessage(voltageA: UInt16, voltageB: UInt16) -> BatteryStatusRxMessage {
        var data = Data([0x23, 0x00])
        data.append(voltageA)
        data.append(voltageB)
        data.append(UInt16(700))
        data.append(contentsOf: [30, 35])
        return BatteryStatusRxMessage(data: data.appendingCRC())!
    }

    func testPlausibleVoltage() {
        XCTAssertTrue(batteryMessage(voltageA: 316, voltageB: 303).hasPlausibleVoltage)
        XCTAssertTrue(batteryMessage(voltageA: 240, voltageB: 240).hasPlausibleVoltage)
        XCTAssertTrue(batteryMessage(voltageA: 180, voltageB: 180).hasPlausibleVoltage)
    }

    func testImplausibleVoltage() {
        // Waking transmitter reports 0 mV before the ADC settles; anything
        // below the ~1.8 V hardware brown-out floor is also physically implausible.
        XCTAssertFalse(batteryMessage(voltageA: 0, voltageB: 0).hasPlausibleVoltage)
        XCTAssertFalse(batteryMessage(voltageA: 300, voltageB: 0).hasPlausibleVoltage)
        XCTAssertFalse(batteryMessage(voltageA: 0, voltageB: 300).hasPlausibleVoltage)
        XCTAssertFalse(batteryMessage(voltageA: 1, voltageB: 1).hasPlausibleVoltage)
        XCTAssertFalse(batteryMessage(voltageA: 300, voltageB: 5).hasPlausibleVoltage)
        XCTAssertFalse(batteryMessage(voltageA: 300, voltageB: 179).hasPlausibleVoltage)
        XCTAssertFalse(batteryMessage(voltageA: 179, voltageB: 300).hasPlausibleVoltage)
    }

    func testLowReadNeedsConfirmation() {
        // First real value after the 0 mV wake-up ramp, e.g. 2700 mV.
        XCTAssertTrue(batteryMessage(voltageA: 300, voltageB: 270).needsConfirmation)
        XCTAssertTrue(batteryMessage(voltageA: 300, voltageB: 279).needsConfirmation)
        XCTAssertFalse(batteryMessage(voltageA: 300, voltageB: 280).needsConfirmation)
        XCTAssertFalse(batteryMessage(voltageA: 316, voltageB: 303).needsConfirmation)
        // Implausible reads are skipped, not confirmed.
        XCTAssertFalse(batteryMessage(voltageA: 0, voltageB: 0).needsConfirmation)
    }
}
