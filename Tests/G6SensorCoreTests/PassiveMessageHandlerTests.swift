//
//  PassiveMessageHandlerTests.swift
//  G6SensorKitTests
//
//  Copyright © 2026 Nightscout Foundation. MIT License.
//
//  The captured-traffic fixtures come from CGMBLEKit's test suite
//  (GlucoseTests, GlucoseBackfillMessageTests), originally xDripG5.
//  Copyright © 2016-2019 LoopKit Authors. (MIT License)
//

import XCTest
@testable import G6SensorCore

class PassiveMessageHandlerTests: XCTestCase {

    // Captured G6 traffic, same fixtures as the codec tests.
    let timeFrame = Data(hexadecimalString: "2500470272007cff710001000000fa1d")!
    let glucoseFrame = Data(hexadecimalString: "3100680a00008a715700cc0006ffc42a")!
    let calibrationFrame = Data(hexadecimalString: "33002b290090012900ae00800050e929001225")!
    let versionFrame = Data(hexadecimalString: "4b0001000011df2900005100037000f00009b6")!
    let backfillAck = GlucoseBackfillMessageTests.glucoseBackfill1.ack
    let backfillFrames = GlucoseBackfillMessageTests.glucoseBackfill1.frames

    let now = Date(timeIntervalSince1970: 1_700_000_000)

    private func handler(seedActivation: Bool = false) -> PassiveMessageHandler {
        PassiveMessageHandler(
            transmitterID: "123456",
            activationDate: seedActivation ? now.addingTimeInterval(-1_000_000) : nil
        )
    }

    // MARK: - Authentication

    func testAuthChallengeIsReported() {
        let events = handler().handleAuthentication(Data(hexadecimalString: "050101")!)

        guard case .observedAuthentication(let isAuthenticated, let isBonded) = events.first else {
            return XCTFail("Expected observedAuthentication, got \(events)")
        }
        XCTAssertTrue(isAuthenticated)
        XCTAssertTrue(isBonded)
    }

    func testOtherAuthTrafficIsIgnored() {
        // AuthRequestRx (0x03) carries nothing worth reporting.
        XCTAssertTrue(handler().handleAuthentication(Data(hexadecimalString: "0300a1b2c3d4e5f6a7b8")!).isEmpty)
    }

    // MARK: - Time and glucose

    func testGlucoseBeforeAnyTimeFrameIsHeld() {
        // Nothing to date it with yet: no event, no error.
        XCTAssertTrue(handler().handleControl(glucoseFrame, at: now).isEmpty)
    }

    func testSeededActivationDateAloneCannotDateGlucose() {
        // The session start time comes from the time message, not the
        // activation date, so a seeded date alone is not enough: held.
        XCTAssertTrue(handler(seedActivation: true).handleControl(glucoseFrame, at: now).isEmpty)
    }

    // MARK: - Glucose held until the time frame that follows it

    /// A time frame at `currentTime` seconds since activation.
    private func timeFrame(currentTime: UInt32, sessionStart: UInt32) -> Data {
        var data = Data([0x25, 0x00])
        data.append(currentTime)
        data.append(sessionStart)
        data.append(UInt32(0))
        return data.appendingCRC()
    }

    /// A glucose frame (0x31) taken at `timestamp` seconds since activation: 120 mg/dL, state OK.
    private func glucoseFrame(timestamp: UInt32) -> Data {
        var data = Data([0x31, 0x00])
        data.append(UInt32(1000))
        data.append(timestamp)
        data.append(UInt16(120))
        data.append(contentsOf: [0x06, 0x00])
        return data.appendingCRC()
    }

    func testHeldGlucoseIsDatedByTheTimeFrameThatFollows() {
        // A fresh setup: xDrip asks for glucose, then time, 0.1 s apart.
        let handler = handler()
        XCTAssertTrue(handler.handleControl(glucoseFrame(timestamp: 99_940), at: now).isEmpty)
        let events = handler.handleControl(timeFrame(currentTime: 100_000, sessionStart: 3600), at: now.addingTimeInterval(0.1))

        XCTAssertEqual(2, events.count)
        guard case .transmitterTime = events.first, case .glucose(let glucose) = events.last else {
            return XCTFail("Expected transmitterTime and glucose, got \(events)")
        }
        XCTAssertEqual(120, glucose.glucoseMgDL)
        XCTAssertEqual(60, now.addingTimeInterval(0.1).timeIntervalSince(glucose.readDate), accuracy: 0.001)
        XCTAssertTrue(glucose.hasValidSensorSession)

        // Delivered once: the next time frame brings nothing more.
        XCTAssertEqual(1, handler.handleControl(timeFrame(currentTime: 100_300, sessionStart: 3600), at: now.addingTimeInterval(300)).count)
    }

    func testHeldGlucoseThatIsNotTheLatestReadingIsDropped() {
        // Held from an earlier link and dated an hour back: not the reading just taken.
        let handler = handler()
        XCTAssertTrue(handler.handleControl(glucoseFrame(timestamp: 96_400), at: now).isEmpty)
        let events = handler.handleControl(timeFrame(currentTime: 100_000, sessionStart: 3600), at: now)
        guard case .transmitterTime = events.first, events.count == 1 else {
            return XCTFail("Expected only transmitterTime, got \(events)")
        }
    }

    // MARK: - Glucose before any time frame, dated from saved dates

    /// The glucose fixture's timestamp, in seconds since activation.
    private var glucoseTimestamp: TimeInterval {
        TimeInterval(GlucoseRxMessage(data: glucoseFrame)!.glucose.timestamp)
    }

    func testSavedActivationAndSessionStartDateTheFirstGlucose() {
        // Migrated or relaunched: the first frame arrives before the other
        // app asks for the time. The reading is 60 s old.
        let activation = now.addingTimeInterval(-glucoseTimestamp - 60)
        let sessionStart = activation.addingTimeInterval(3600)
        let handler = PassiveMessageHandler(transmitterID: "123456", activationDate: activation, sessionStartDate: sessionStart)
        let events = handler.handleControl(glucoseFrame, at: now)

        guard case .glucose(let glucose) = events.first, events.count == 1 else {
            return XCTFail("Expected glucose, got \(events)")
        }
        XCTAssertEqual(204, glucose.glucoseMgDL)
        XCTAssertEqual(now.addingTimeInterval(-60), glucose.readDate)
        XCTAssertTrue(glucose.hasValidSensorSession)
        XCTAssertEqual(sessionStart, glucose.sessionStartDate)
    }

    func testSavedDatesThatDateTheGlucoseFarOffAreNotUsed() {
        // A wrong saved activation (transmitter swapped, or a restarted
        // session) dates the frame far from now: dropped, as without seeds.
        for offset in [-3600.0, -(PassiveMessageHandler.seededReadingMaxAge + 30), 120, 1_000_000] {
            let activation = now.addingTimeInterval(-glucoseTimestamp + offset)
            let handler = PassiveMessageHandler(transmitterID: "123456", activationDate: activation,
                                                sessionStartDate: activation.addingTimeInterval(60))
            // Not dated from the seeds: held for a time frame instead.
            XCTAssertTrue(handler.handleControl(glucoseFrame, at: now).isEmpty, "Offset \(offset)")
        }
    }

    func testSessionStartAfterNowIsNotUsed() {
        let activation = now.addingTimeInterval(-glucoseTimestamp)
        let handler = PassiveMessageHandler(transmitterID: "123456", activationDate: activation,
                                            sessionStartDate: now.addingTimeInterval(600))
        XCTAssertTrue(handler.handleControl(glucoseFrame, at: now).isEmpty)
    }

    func testObservedTimeFrameTakesOverFromSavedDates() {
        // Saved dates that would be accepted, but a time frame was seen:
        // the observed one dates the reading.
        let activation = now.addingTimeInterval(-glucoseTimestamp - 60)
        let handler = PassiveMessageHandler(transmitterID: "123456", activationDate: activation,
                                            sessionStartDate: activation.addingTimeInterval(3600))
        handler.handleControl(timeFrame, at: now)
        guard case .glucose(let glucose) = handler.handleControl(glucoseFrame, at: now).first else {
            return XCTFail("Expected glucose")
        }
        let observed = now.addingTimeInterval(-TimeInterval(TransmitterTimeRxMessage(data: timeFrame)!.currentTime))
        XCTAssertEqual(observed, glucose.activationDate)
    }

    func testTimeFrameDerivesActivationDate() {
        let handler = handler()
        let events = handler.handleControl(timeFrame, at: now)

        let currentTime = TransmitterTimeRxMessage(data: timeFrame)!.currentTime
        let expected = now.addingTimeInterval(-TimeInterval(currentTime))

        guard case .transmitterTime(let activationDate) = events.first, events.count == 1 else {
            return XCTFail("Expected transmitterTime, got \(events)")
        }
        XCTAssertEqual(expected, activationDate)
        XCTAssertEqual(expected, handler.activationDate)
    }

    func testGlucoseAfterTimeFrame() {
        let handler = handler()
        handler.handleControl(timeFrame, at: now)
        let events = handler.handleControl(glucoseFrame, at: now)

        guard case .glucose(let glucose) = events.first, events.count == 1 else {
            return XCTFail("Expected glucose, got \(events)")
        }
        XCTAssertEqual(204, glucose.glucoseMgDL)
        XCTAssertEqual(.known(.ok), glucose.state)
        XCTAssertTrue(glucose.hasValidSensorSession)
        XCTAssertNil(glucose.lastCalibration)
    }

    // MARK: - Calibration

    func testCalibrationIsCachedAndAttachedToLaterReadings() {
        let handler = handler()
        XCTAssertTrue(handler.handleControl(calibrationFrame, at: now).isEmpty)

        handler.handleControl(timeFrame, at: now)
        let events = handler.handleControl(glucoseFrame, at: now)

        guard case .glucose(let glucose) = events.first else {
            return XCTFail("Expected glucose, got \(events)")
        }
        XCTAssertNotNil(glucose.lastCalibration)
    }

    // MARK: - Transmitter version

    func testTransmitterVersionIsForwarded() {
        let events = handler().handleControl(versionFrame, at: now)

        guard case .transmitterVersion(let message) = events.first, events.count == 1 else {
            return XCTFail("Expected transmitterVersion, got \(events)")
        }
        XCTAssertEqual(112, message.transmitterExpiryInDays)
    }

    // MARK: - Backfill

    private func primedHandler() -> PassiveMessageHandler {
        let handler = handler()
        handler.handleControl(timeFrame, at: now)
        return handler
    }

    func testCompleteBackfill() {
        let handler = primedHandler()
        for frame in backfillFrames {
            handler.handleBackfill(frame)
        }
        let events = handler.handleControl(backfillAck, at: now)

        guard case .backfill(let readings) = events.first, events.count == 1 else {
            return XCTFail("Expected backfill, got \(events)")
        }
        XCTAssertEqual(5, readings.count)
        XCTAssertEqual(139, readings.first?.glucoseMgDL)
        XCTAssertEqual(121, readings.last?.glucoseMgDL)
    }

    func testBackfillAckWithoutFramesIsAnError() {
        let events = primedHandler().handleControl(backfillAck, at: now)

        guard case .error = events.first, events.count == 1 else {
            return XCTFail("Expected a single error, got \(events)")
        }
    }

    func testBackfillEmptyWindowIsNotAnError() {
        // An ack reporting zero bytes stored is an empty result.
        var ack = Data([0x51, 0x00, 0x00, 0x00])
        ack.append(UInt32(1000))
        ack.append(UInt32(2000))
        ack.append(UInt32(0))
        ack.append(UInt16(0))
        ack = ack.appendingCRC()

        XCTAssertTrue(primedHandler().handleControl(ack, at: now).isEmpty)
    }

    func testBackfillCRCMismatch() {
        let handler = primedHandler()
        for frame in backfillFrames {
            handler.handleBackfill(frame)
        }

        // Same ack but a corrupted buffer CRC (message CRC recomputed so the
        // ack itself still parses).
        var bytes = [UInt8](backfillAck)
        bytes[16] ^= 0xff
        let corrupted = Data(bytes[0..<18]).appendingCRC()

        let events = handler.handleControl(corrupted, at: now)

        guard case .error = events.first, events.count == 1 else {
            return XCTFail("Expected a single error, got \(events)")
        }
    }

    func testIncompleteBackfillIsDroppedWithError() {
        let handler = primedHandler()
        // Two of the three frames: cannot verify CRC or ack.endTime in passive mode.
        handler.handleBackfill(backfillFrames[0])
        handler.handleBackfill(backfillFrames[1])
        let events = handler.handleControl(backfillAck, at: now)

        guard case .error = events.first, events.count == 1 else {
            return XCTFail("Expected only an error for incomplete passive backfill, got \(events)")
        }
    }

    func testAllCapturedGlucoseBackfillsAreDelivered() {
        for (index, entry) in GlucoseBackfillMessageTests.allGlucoseBackfills.enumerated() {
            let handler = primedHandler()
            for frame in entry.fixture.frames {
                handler.handleBackfill(frame)
            }
            let events = handler.handleControl(entry.fixture.ack, at: now)

            guard case .backfill(let readings) = events.first, events.count == 1 else {
                return XCTFail("Fixture \(index + 1): expected backfill, got \(events)")
            }
            XCTAssertEqual(entry.expectedCount, readings.count, "Fixture \(index + 1)")
        }
    }

    func testNonGlucoseBackfillsAreIgnored() {
        // Real captured non-glucose (encrypted/telemetry) Dexcom backfills from
        // CGMBLEKit where bufferLength and bufferCRC match (including fixture 1,
        // where first.timestamp <= last.timestamp also holds by chance).
        for (index, fixture) in GlucoseBackfillMessageTests.allNotGlucoseBackfills.enumerated() {
            let handler = primedHandler()
            for frame in fixture.frames {
                handler.handleBackfill(frame)
            }

            XCTAssertTrue(handler.handleControl(fixture.ack, at: now).isEmpty, "Fixture \(index + 1)")
        }
    }

    func testBackfillWithOutOfOrderMiddleReadingIsIgnored() {
        let handler = handler()
        _ = handler.handleControl(timeFrame(currentTime: 2000, sessionStart: 100), at: now)

        // Three readings whose outer endpoints match ack (1000...1600), but the
        // middle timestamp (1900) is outside/out-of-order.
        var payload = Data([0xbc, 0x46, 0x00, 0x00])
        for ts: UInt32 in [1000, 1900, 1600] {
            payload.append(ts)
            payload.append(UInt16(120))
            payload.append(contentsOf: [0x06, 0x00])
        }
        let frame1 = Data([0x01, 0x00]) + payload[0..<18]
        let frame2 = Data([0x02, 0x00]) + payload[18...]
        let combined = frame1 + frame2

        var ack = Data([0x51, 0x00, 0x01, 0x00])
        ack.append(UInt32(1000))
        ack.append(UInt32(1600))
        ack.append(UInt32(combined.count))
        ack.append(combined.crc16)
        ack = ack.appendingCRC()

        handler.handleBackfill(frame1)
        handler.handleBackfill(frame2)

        XCTAssertTrue(handler.handleControl(ack, at: now).isEmpty)
    }

    func testFutureDatedBackfillIsRejected() {
        let handler = handler()
        // Time frame puts currentTime at 5,000,000, while backfillAck has
        // readings at 5,439,415...5,440,614 (~5 days in the future).
        _ = handler.handleControl(timeFrame(currentTime: 5_000_000, sessionStart: 100), at: now)
        for frame in backfillFrames {
            handler.handleBackfill(frame)
        }
        let events = handler.handleControl(backfillAck, at: now)

        guard case .error = events.first, events.count == 1 else {
            return XCTFail("Expected error for future-dated backfill, got \(events)")
        }
    }

    func testResetBackfillBufferDiscardsStaleFrames() {
        let handler = primedHandler()
        for frame in backfillFrames {
            handler.handleBackfill(frame)
        }
        handler.resetBackfillBuffer()

        let events = handler.handleControl(backfillAck, at: now)
        guard case .error = events.first, events.count == 1 else {
            return XCTFail("Expected error after resetBackfillBuffer, got \(events)")
        }
    }

    func testBackfillDroppedBeforeAnyTimeFrame() {
        let handler = handler()
        for frame in backfillFrames {
            handler.handleBackfill(frame)
        }
        let events = handler.handleControl(backfillAck, at: now)

        guard case .error = events.first, events.count == 1 else {
            return XCTFail("Expected a single error, got \(events)")
        }
    }

    // MARK: - Unknown traffic

    func testUnknownOpcode() {
        // 0x7f is not an opcode at all.
        let events = handler().handleControl(Data(hexadecimalString: "7f00aa55")!, at: now)
        guard case .unknown(let data) = events.first, events.count == 1 else {
            return XCTFail("Expected unknown, got \(events)")
        }
        XCTAssertEqual("7f00aa55", data.hexadecimalString)
    }

    func testKnownUnhandledOpcodeIsIgnored() {
        // Battery and session-stop replies are the other client's business.
        for hex in ["2300aa55", "2900aa55"] {
            XCTAssertTrue(handler().handleControl(Data(hexadecimalString: hex)!, at: now).isEmpty, hex)
        }
    }
}
