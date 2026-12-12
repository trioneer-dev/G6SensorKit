//
//  LowBatteryConfirmationTests.swift
//  G6SensorKit
//
//  Copyright © 2026 Nightscout Foundation. MIT License.
//

import XCTest
@testable import G6SensorCore

final class LowBatteryConfirmationTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func read(voltageB: UInt16) -> BatteryStatusRxMessage {
        var data = Data([0x23, 0x00])
        data.append(UInt16(300))
        data.append(voltageB)
        data.append(UInt16(700))
        data.append(contentsOf: [30, 35])
        return BatteryStatusRxMessage(data: data.appendingCRC())!
    }

    func testHealthyReadIsStoredImmediately() {
        var confirmation = LowBatteryConfirmation()
        XCTAssertTrue(confirmation.shouldStore(read(voltageB: 300), at: t0))
    }

    func testLowReadIsStoredOnlyWhenConfirmed() {
        var confirmation = LowBatteryConfirmation()
        XCTAssertFalse(confirmation.shouldStore(read(voltageB: 270), at: t0))
        XCTAssertTrue(confirmation.shouldStore(read(voltageB: 270), at: t0.addingTimeInterval(300)))
    }

    func testLowFirstValueAfterWakeIsDiscardedWhenNextReadIsHealthy() {
        var confirmation = LowBatteryConfirmation()
        XCTAssertFalse(confirmation.shouldStore(read(voltageB: 270), at: t0))
        XCTAssertTrue(confirmation.shouldStore(read(voltageB: 300), at: t0.addingTimeInterval(300)))
        // The healthy read cleared the pending one; a later low read starts over.
        XCTAssertFalse(confirmation.shouldStore(read(voltageB: 270), at: t0.addingTimeInterval(600)))
    }

    func testStalePendingReadDoesNotConfirm() {
        var confirmation = LowBatteryConfirmation()
        XCTAssertFalse(confirmation.shouldStore(read(voltageB: 270), at: t0))
        let later = t0.addingTimeInterval(LowBatteryConfirmation.maxPendingAge + 1)
        XCTAssertFalse(confirmation.shouldStore(read(voltageB: 270), at: later))
        XCTAssertTrue(confirmation.shouldStore(read(voltageB: 270), at: later.addingTimeInterval(300)))
    }

    func testOneMissedCycleStillConfirms() {
        var confirmation = LowBatteryConfirmation()
        XCTAssertFalse(confirmation.shouldStore(read(voltageB: 270), at: t0))
        XCTAssertTrue(confirmation.shouldStore(read(voltageB: 270), at: t0.addingTimeInterval(600)))
    }

    func testResetForgetsPendingRead() {
        var confirmation = LowBatteryConfirmation()
        XCTAssertFalse(confirmation.shouldStore(read(voltageB: 270), at: t0))
        confirmation.reset()
        XCTAssertFalse(confirmation.shouldStore(read(voltageB: 270), at: t0.addingTimeInterval(300)))
    }
}
