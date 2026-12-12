//
//  PassiveMessageHandlerTests.swift
//  G6SensorKitTests
//
//  Copyright © 2026 Nightscout Foundation. MIT License.
//
//  The captured-traffic fixtures come from CGMBLEKit's test suite
//  (GlucoseTests, GlucoseBackfillMessageTests), originally xDripG5.
//  Copyright © 2016-2018 LoopKit Authors. (MIT License)
//

import XCTest
@testable import G6SensorCore

class PassiveMessageHandlerTests: XCTestCase {

    // Captured G6 traffic, same fixtures as the codec tests.
    let timeFrame = Data(hexadecimalString: "2500470272007cff710001000000fa1d")!
    let glucoseFrame = Data(hexadecimalString: "3100680a00008a715700cc0006ffc42a")!
    let calibrationFrame = Data(hexadecimalString: "33002b290090012900ae00800050e929001225")!
    let versionFrame = Data(hexadecimalString: "4b0001000011df2900005100037000f00009b6")!
    let backfillAck = Data(hexadecimalString: "51000100b7ff52006604530032000000e6cb9805")!
    let backfillFrames = [
        Data(hexadecimalString: "0100bc460000b7ff52008b0006eee30053008500")!,
        Data(hexadecimalString: "020006eb0f025300800006ee3a0353007e0006f5")!,
        Data(hexadecimalString: "030066045300790006f8")!,
    ]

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

    func testNonGlucoseBackfillIsIgnored() {
        // Real captured non-glucose (encrypted/telemetry) Dexcom backfill where
        // bufferLength and bufferCRC match AND first.timestamp <= last.timestamp
        // by chance (testNotGlucoseBackfill1 in GlucoseBackfillMessageTests).
        let ack = Data(hexadecimalString: "5100010339410e0085a90e00ac06000070ca9143")!
        let frameHexes = [
            "01c04a4f4a5558ef554453b7392a0df008571a7f", "02c0451e0d74bdec596b633cf2b03d511ef3d048",
            "03c009145e959ca51f7a1663ca31676b175d7bc7", "04c0de00c954fcd3281d5163ed873cdc136fca3e",
            "05c0c7da188dd5fbb8997206da1cc8d0c22f8434", "06c04d50b29df06b12e7162f2d73fd553e44e469",
            "07c02b4bb61d66cf6e949ee0f07dbe0cc12127ae", "08c03bf887be09ece7595adfee494b25368103b4",
            "09c07eefb9b5398468a53f00355341d19b50c8b1", "0ac028f0ddb4dc09a2c74deedf7fdff13fcd6b0e",
            "0bc0ad2d7311ac9ec1908fb7ee5557c463ea4fea", "0cc0bf3c62d9aa62d7c3d447c959b51d31fd016d",
            "0dc0278116abd1252ad66c894a39ed7c6d72086e", "0ec0aaee3bf9b05ccb7b23e1c27d777173c4d9fd",
            "0fc044048720d76a696249737f999f944995e44e", "10c0495e4cb7f22327a920a843de1b4522a68108",
            "11c058c482389192ed920e322b71900d747a9492", "12c0eac06906ff4863f0e8da07d1ead29fc15bd3",
            "13c0c0be38548fe9e229c64c9c0f3e9b4c4c1d83", "14c018a936bdde548e4244093e77c87adda0a1cf",
            "15c0fb97d1d147dd0bc6552faa4d62ab553e1682", "16c0f15f8cb77decb934bfe0c711a026dd4bf36b",
            "17c0bd268b0eee07ed20a0f3856ea449b1503708", "18c00872ed5a996a13480b81fc82b6ca1e7dd379",
            "19c06fb4c5bc84e63688b0a77edbab85bfb61b45", "1ac071d29d30edb43db6b8e114bbbcd67f9dd3a9",
            "1bc0569e17a8a80c015def11ddce1b8f194ff6e2", "1cc0df79ffbc1e077fe249b47550feb5dcd53044",
            "1dc0b557e2ba03caed61de30221b0330e1cc49b1", "1ec006f05e739d737939baf8b14a8b7a6faae96e",
            "1fc00b82d430e9e75fb8e7e2affbdd292a41fad2", "20c0fbf8e8f2686aaaf19d2809eecd3bd4f63516",
            "21c0a7df809e73538e459c1a9cd27a566f636e22", "22c0dbb3c23d7d7847dee77311287e6c6b192eb4",
            "23c0d30038d70241a80b9e390778a897dd1632cc", "24c0177b23127b464c07a499abeff05f13e40998",
            "25c0855350c7c4a335e95d2e569996639e8341b4", "26c0d42874475710a50764d4a4166c0e420aff7f",
            "27c0facb1d61cb8057de64546fc9f24f93603093", "28c080befb84f22c60d398f017dde114d0557b27",
            "29c07555e92425342c0674b62fa517b13ba0e3b0", "2ac0923624bce36c89fade1f66bd7ae1e8e7d598",
            "2bc0d345ceea668373d31f95b03a6ee7fff1a3b5", "2cc045e409b8d31dd53ae9d353f35738819fbb79",
            "2dc0a5d31fd3c3b7b217d3f79b245d3714b0523d", "2ec0eb576e0193584bff8ecada0dc54e4ebde86c",
            "2fc092b8ef52003f8b76e90d920ca738c998bb70", "30c07cfa0f7a69d14b79f605d254a164fd67c658",
            "31c049a329162e03f41c12db845b73301f5bbb81", "32c08a21ca0995b5aa413897ea9e2b7c563ced07",
            "33c05d51a18e19209f1c55054bd2f74677c71070", "34c0299e29ae5576a220b0b767fc4e898aaf2df1",
            "35c0bbb554546b69c53b4b3a63bd524bfbe728e6", "36c0cd4e8c6e10e72950e66bfa0d23b954a7aede",
            "37c0ea5df836af737298d44b4b156ced47727920", "38c02303edefc4916cfdba55829426c153d0d30c",
            "39c0dfee091fea60c2da239c9aabef8eddbe49b5", "3ac02788f23fb030e7606329ed24cbee10bc20eb",
            "3bc00a601d46c10bab8cdf04513a47550b0e4fe5", "3cc072ea5e514432c81e325464e1ac2d659378d2",
            "3dc0f050e994caa508fdea7202ed70a4acc6e8ab", "3ec069ab0d13863943415b492569db29b9594dbe",
            "3fc02c37277a98b88956f0def9ad866f44ca6d9f", "40c0e5bd6aa2dbd835fab2ec238de4a635a3f6cb",
            "41c0aafa8812d94d5fe722b3ecfb74eb4c12c622", "42c08c5b4bb2f28069fc6f9dcb26bc84c0cc01c7",
            "43c04ad95cefa1f62a18fa2c5a05bac208685cdb", "44c0ffe910ddc010b30f457578ab24a866b8a94d",
            "45c01b0bb36e58f401eb15da2e6710721e39c573", "46c06165075618fc9626c53acdd9cb8bcfb0719f",
            "47c081599f76725e30d4de39cdcc7f7c0c918d68", "48c0563b99dce4913105b793f4d539fe668feef6",
            "49c04ebaaf9f4dfda6cac4d617cd07098fec39f0", "4ac04c1ae961bc4f3e2cd395396dc8098bbf4bd5",
            "4bc0d95ed88f296e8d68c35085af86e5ef8d8bf0", "4cc0658ccce111259ce8ac5cbedfc46deda77433",
            "4dc05fda2f8d2885082db4b1356c5e2a0e830471", "4ec066c7813ff84a9da11fe343e5a95bbfa3082c",
            "4fc03bcfd6fe6d9657d04f06ed7bc461ebe18d47", "50c035bbe880ba24d7c84f73ae061b33d62a1845",
            "51c0650f0a6bbc91b2771549cf49a5a4faf8b278", "52c07ac551477e6cd10fe6a3b43d62b02569d110",
            "53c005f79d6de0ec017e7a0c98961ce6770f885d", "54c0d05fee0b5f5bf9de8c61b58f8634ecbf3347",
            "55c0e0c7d345fbc40f35aed12e82f8ccb0ed9335", "56c0b1c8b263179e",
        ]

        let handler = primedHandler()
        for hex in frameHexes {
            handler.handleBackfill(Data(hexadecimalString: hex)!)
        }

        XCTAssertTrue(handler.handleControl(ack, at: now).isEmpty)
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
