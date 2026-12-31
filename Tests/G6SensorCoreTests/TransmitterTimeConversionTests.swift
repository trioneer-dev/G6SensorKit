//
//  TransmitterTimeConversionTests.swift
//  G6SensorKit
//
//  Copyright © 2026 Nightscout Foundation. MIT License.
//

import XCTest
@testable import G6SensorCore

final class TransmitterTimeConversionTests: XCTestCase {
    private let activation = Date(timeIntervalSince1970: 1_700_000_000)

    private func time(after seconds: TimeInterval) -> UInt32 {
        TransmitterSession.transmitterTime(of: activation.addingTimeInterval(seconds), activationDate: activation)
    }

    func testDateAfterActivationIsSecondsSinceActivation() {
        XCTAssertEqual(time(after: 7_469_288), 7_469_288)
    }

    func testFractionIsDropped() {
        XCTAssertEqual(time(after: 299.9), 299)
    }

    func testActivationItselfIsZero() {
        XCTAssertEqual(time(after: 0), 0)
    }

    /// Regression: a command queued before the transmitter's clock started
    /// trapped in the UInt32 conversion.
    func testDateBeforeActivationIsZero() {
        XCTAssertEqual(time(after: -0.5), 0)
        XCTAssertEqual(time(after: -3600), 0)
    }

    func testDateBeyondTheClockRangeIsItsMaximum() {
        XCTAssertEqual(time(after: TimeInterval(UInt32.max)), UInt32.max)
        XCTAssertEqual(time(after: TimeInterval(UInt32.max) * 2), UInt32.max)
    }

    func testNotANumberIsZero() {
        XCTAssertEqual(
            TransmitterSession.transmitterTime(of: Date(timeIntervalSince1970: .nan), activationDate: activation),
            0
        )
    }
}
