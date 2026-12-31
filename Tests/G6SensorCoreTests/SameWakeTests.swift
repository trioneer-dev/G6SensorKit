//
//  SameWakeTests.swift
//  G6SensorKit
//
//  Copyright © 2026 Nightscout Foundation. MIT License.
//

import XCTest
@testable import G6SensorCore

final class SameWakeTests: XCTestCase {
    private let read = Date(timeIntervalSince1970: 1_700_000_000)

    private func isSameWake(after seconds: TimeInterval) -> Bool {
        TransmitterSession.isSameWake(lastGlucoseRead: read, now: read.addingTimeInterval(seconds))
    }

    func testNoReadingYetIsNotTheSameWake() {
        XCTAssertFalse(TransmitterSession.isSameWake(lastGlucoseRead: nil, now: read))
    }

    func testConnectionRightAfterAReadingIsTheSameWake() {
        XCTAssertTrue(isSameWake(after: 0))
        XCTAssertTrue(isSameWake(after: 3))
        XCTAssertTrue(isSameWake(after: TransmitterSession.sameWakeInterval - 0.1))
    }

    func testConnectionAtTheIntervalIsANewWake() {
        XCTAssertFalse(isSameWake(after: TransmitterSession.sameWakeInterval))
    }

    func testNextCycleIsANewWake() {
        XCTAssertFalse(isSameWake(after: 5 * 60))
    }

    /// The phone's clock was set back: the next connection must not be skipped.
    func testReadingInTheFutureIsNotTheSameWake() {
        XCTAssertFalse(isSameWake(after: -1))
        XCTAssertFalse(isSameWake(after: -3600))
    }
}
