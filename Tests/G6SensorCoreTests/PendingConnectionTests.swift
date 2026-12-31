//
//  PendingConnectionTests.swift
//  G6SensorKit
//
//  Copyright © 2026 Nightscout Foundation. MIT License.
//

import CoreBluetooth
import XCTest
@testable import G6SensorCore

final class PendingConnectionTests: XCTestCase {
    func testPendingConnectionIsLeftAlone() {
        XCTAssertFalse(TransmitterConnection.shouldRequestConnection(whilePeripheralIs: .connecting))
    }

    func testNoPeripheralYetStartsLooking() {
        XCTAssertTrue(TransmitterConnection.shouldRequestConnection(whilePeripheralIs: nil))
    }

    func testDroppedLinkIsLookedForAgain() {
        XCTAssertTrue(TransmitterConnection.shouldRequestConnection(whilePeripheralIs: .disconnected))
        XCTAssertTrue(TransmitterConnection.shouldRequestConnection(whilePeripheralIs: .disconnecting))
    }

    /// A live link is handled by the scan itself, which does nothing for it.
    func testLiveLinkIsLeftToTheScan() {
        XCTAssertTrue(TransmitterConnection.shouldRequestConnection(whilePeripheralIs: .connected))
    }
}
