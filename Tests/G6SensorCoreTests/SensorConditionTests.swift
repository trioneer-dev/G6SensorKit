//
//  SensorConditionTests.swift
//  G6SensorCoreTests
//
//  Copyright © 2026 Nightscout Foundation. MIT License.
//

import XCTest
@testable import G6SensorCore

class SensorConditionTests: XCTestCase {
    private let now = Date(timeIntervalSinceReferenceDate: 0)

    private func condition(_ raw: UInt8?, stateAge: TimeInterval?, readingAge: TimeInterval?) -> SensorCondition? {
        return SensorCondition.current(
            state: raw.map(CalibrationState.init(rawValue:)),
            stateDate: stateAge.map { now.addingTimeInterval(-$0) },
            latestReadingDate: readingAge.map { now.addingTimeInterval(-$0) },
            now: now
        )
    }

    func testRecentReadingsAreFine() {
        XCTAssertNil(condition(6, stateAge: 0, readingAge: 0))
        XCTAssertNil(condition(7, stateAge: 0, readingAge: 0))
    }

    func testNothingKnownYet() {
        XCTAssertNil(condition(nil, stateAge: nil, readingAge: nil))
    }

    func testTemporaryIssueDoesNotDependOnTheLastReading() {
        XCTAssertEqual(condition(18, stateAge: 0, readingAge: 5 * 60), .temporaryIssue)
        XCTAssertEqual(condition(18, stateAge: 0, readingAge: 60 * 60), .temporaryIssue)
        XCTAssertEqual(condition(18, stateAge: 0, readingAge: nil), .temporaryIssue)
    }

    func testSignalLossOutranksTemporaryIssue() {
        XCTAssertEqual(condition(18, stateAge: 20 * 60, readingAge: 60 * 60), .temporaryIssue)
        XCTAssertEqual(condition(18, stateAge: 20 * 60 + 1, readingAge: 60 * 60), .signalLoss)
        XCTAssertEqual(condition(18, stateAge: 20 * 60 + 1, readingAge: nil), .signalLoss)
    }

    func testFailureOutranksSignalLoss() {
        for raw: UInt8 in [11, 12, 15, 16, 17] {
            XCTAssertEqual(condition(raw, stateAge: 0, readingAge: 5 * 60), .failed, "raw \(raw)")
            XCTAssertEqual(condition(raw, stateAge: 60 * 60, readingAge: 60 * 60), .failed, "raw \(raw)")
        }
    }

    /// States that explain nothing by themselves keep ending in a signal loss.
    func testOtherStatesWithoutReadingsAreASignalLoss() {
        for raw in UInt8.min...UInt8.max where ![11, 12, 15, 16, 17, 18].contains(raw) {
            XCTAssertNil(condition(raw, stateAge: 0, readingAge: 20 * 60), "raw \(raw)")
            XCTAssertEqual(condition(raw, stateAge: 0, readingAge: 20 * 60 + 1), .signalLoss, "raw \(raw)")
        }
    }

    /// State saved by a build that did not record when it was reported.
    func testUndatedStateFallsBackToTheLastReading() {
        XCTAssertEqual(condition(18, stateAge: nil, readingAge: 5 * 60), .temporaryIssue)
        XCTAssertEqual(condition(18, stateAge: nil, readingAge: 25 * 60), .signalLoss)
    }
}
