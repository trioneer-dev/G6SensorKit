//
//  PassiveMessageHandler.swift
//  G6SensorKit
//
//  Adapted for G6SensorKit from CGMBLEKit (Transmitter.swift's passive
//  control-response dispatcher), originally xDripG5, created by Nathan
//  Racklyeft on 11/22/15.
//  Copyright © 2015 Nathan Racklyeft. (MIT License)
//  Copyright © 2026 Nightscout Foundation. MIT License.
//
//  Adaptation: the opcode switch, time-message caching and backfill frame
//  validation follow CGMBLEKit's passive path, restructured into a pure type
//  with no CoreBluetooth so the whole decode path is unit-testable.
//

import Foundation
import os.log


/// What an observed frame turned into. Forwarded to the session delegate.
enum PassiveEvent {
    /// Another client completed the auth exchange; an authenticated, bonded
    /// one is when the session subscribes to control.
    case observedAuthentication(isAuthenticated: Bool, isBonded: Bool)

    /// A time frame was observed; carries the derived activation date.
    case transmitterTime(activationDate: Date)

    case glucose(Glucose)

    case backfill([Glucose])

    case transmitterVersion(TransmitterVersionRxMessage)

    case unknown(Data)

    case error(TransmitterError)
}


/// Stateful decoder for observed traffic. A glucose frame cannot be dated
/// until a time frame has been observed (the glucose timestamp is seconds
/// since transmitter activation), so time frames are cached. A glucose frame
/// arriving before the first one is dated from the saved activation and
/// session start, or else held until the next time frame dates it.
final class PassiveMessageHandler {

    private let transmitterID: String

    /// Seeded from persisted state and corrected by every observed time
    /// frame.
    private(set) var activationDate: Date?

    /// The persisted sensor session start. With the persisted activation it
    /// dates a glucose frame seen before any time frame (the first one after
    /// a launch or a migration from CGMBLEKit: another app often asks for
    /// glucose before time). Without it such frames are held (`heldGlucose`).
    private let seededSessionStart: Date?

    private var lastTimeMessage: TransmitterTimeRxMessage?

    /// A glucose frame seen before any time frame that the saved dates could
    /// not date (a fresh setup has none). The other app usually asks for the
    /// time right after the glucose, so the next time frame dates it.
    private var heldGlucose: GlucoseRxMessage?

    /// A glucose frame dated without a time frame of its own (from the seeds,
    /// or held until the next one) must come out as the reading just taken:
    /// at most a minute ahead of now, and no older than one reading interval
    /// and a half. A wrong seed (the transmitter swapped or its session
    /// restarted elsewhere), or a frame held from an earlier link, dates it
    /// far off and it is dropped instead.
    static let seededReadingMaxAhead: TimeInterval = 60
    static let seededReadingMaxAge: TimeInterval = 450

    private var lastCalibration: CalibrationDataRxMessage?

    /// Frames accumulate whenever they arrive; the acknowledgement on the
    /// control characteristic is what validates and triggers decoding.
    private var backfillBuffer: GlucoseBackfillFrameBuffer?

    private let log = OSLog(category: "PassiveMessageHandler")

    init(transmitterID: String, activationDate: Date? = nil, sessionStartDate: Date? = nil) {
        self.transmitterID = transmitterID
        self.activationDate = activationDate
        self.seededSessionStart = sessionStartDate
    }

    // MARK: - Authentication characteristic

    func handleAuthentication(_ data: Data) -> [PassiveEvent] {
        // Only the challenge response carries anything worth reporting; the
        // rest of the auth exchange is ignored.
        guard let message = AuthChallengeRxMessage(data: data) else {
            return []
        }

        return [.observedAuthentication(isAuthenticated: message.isAuthenticated, isBonded: message.isBonded)]
    }

    // MARK: - Control characteristic

    func handleControl(_ data: Data, at date: Date = Date()) -> [PassiveEvent] {
        guard let first = data.first, let opcode = Opcode(rawValue: first) else {
            return [.unknown(data)]
        }

        switch opcode {
        case .transmitterTimeRx:
            guard let message = TransmitterTimeRxMessage(data: data) else {
                return [.unknown(data)]
            }

            lastTimeMessage = message
            let activation = date.addingTimeInterval(-TimeInterval(message.currentTime))
            activationDate = activation
            var events: [PassiveEvent] = [.transmitterTime(activationDate: activation)]
            if let held = heldGlucose {
                heldGlucose = nil
                let glucose = Glucose(
                    transmitterID: transmitterID,
                    glucoseMessage: held,
                    timeMessage: message,
                    calibrationMessage: lastCalibration,
                    activationDate: activation
                )
                if isLiveReading(glucose, at: date) {
                    log.default("Held glucose frame dated by the time frame that followed it")
                    events.append(.glucose(glucose))
                } else {
                    log.default("Held glucose frame is not the reading just taken: dropping it")
                }
            }
            return events

        case .glucoseRx, .glucoseG6Rx:
            guard let message = GlucoseRxMessage(data: data) else {
                return [.unknown(data)]
            }

            guard let timeMessage = lastTimeMessage, let activationDate = activationDate else {
                if let glucose = seededGlucose(message, at: date) {
                    log.default("Glucose frame before any time frame: dated from the saved activation and session start")
                    return [.glucose(glucose)]
                }
                log.default("Glucose frame before any time frame: holding it for the next time frame")
                heldGlucose = message
                return []
            }

            let glucose = Glucose(
                transmitterID: transmitterID,
                glucoseMessage: message,
                timeMessage: timeMessage,
                calibrationMessage: lastCalibration,
                activationDate: activationDate
            )
            return [.glucose(glucose)]

        case .glucoseBackfillRx:
            guard let ack = GlucoseBackfillRxMessage(data: data) else {
                return [.unknown(data)]
            }
            return handleBackfillAcknowledgement(ack, at: date)

        case .calibrationDataRx:
            guard let message = CalibrationDataRxMessage(data: data) else {
                return [.unknown(data)]
            }
            lastCalibration = message
            return []

        case .transmitterVersionRx:
            guard let message = TransmitterVersionRxMessage(data: data) else {
                return [.unknown(data)]
            }
            return [.transmitterVersion(message)]

        default:
            // A known opcode this session has no use for (battery, session
            // start/stop replies): not worth an "unknown data" log every cycle.
            return []
        }
    }

    // MARK: - Backfill characteristic

    /// Appends an observed frame to the buffer. Decoding happens when the
    /// acknowledgement arrives on the control characteristic.
    func handleBackfill(_ data: Data) {
        guard data.count > 2 else {
            return
        }

        // Byte 0 is the frame index, byte 1 the buffer identifier.
        if data[0] == 1 {
            log.default("Starting new observed backfill buffer with ID %d", data[1])
            backfillBuffer = GlucoseBackfillFrameBuffer(identifier: data[1])
        }

        backfillBuffer?.append(data)
    }

    /// Discards any in-progress backfill frames so leftover frames from an
    /// earlier connection cannot be paired with a later acknowledgement.
    func resetBackfillBuffer() {
        backfillBuffer = nil
    }

    // MARK: - Private

    /// A glucose frame dated from the persisted activation and session start,
    /// when both are known and give a plausible date for a live reading.
    private func seededGlucose(_ message: GlucoseRxMessage, at date: Date) -> Glucose? {
        guard let activation = activationDate, let sessionStart = seededSessionStart else {
            return nil
        }
        let current = date.timeIntervalSince(activation)
        let start = sessionStart.timeIntervalSince(activation)
        guard current >= 0, current < Double(UInt32.max), start >= 0, start <= current else {
            return nil
        }
        let timeMessage = TransmitterTimeRxMessage(status: 0, currentTime: UInt32(current), sessionStartTime: UInt32(start))
        let glucose = Glucose(
            transmitterID: transmitterID,
            glucoseMessage: message,
            timeMessage: timeMessage,
            calibrationMessage: lastCalibration,
            activationDate: activation
        )
        guard isLiveReading(glucose, at: date) else {
            log.default("Saved activation dates the glucose frame %{public}@ s from now: not using it",
                        String(Int(glucose.readDate.timeIntervalSince(date))))
            return nil
        }
        return glucose
    }

    private func isLiveReading(_ glucose: Glucose, at date: Date) -> Bool {
        let age = date.timeIntervalSince(glucose.readDate)
        return age >= -Self.seededReadingMaxAhead && age <= Self.seededReadingMaxAge
    }

    private func handleBackfillAcknowledgement(_ ack: GlucoseBackfillRxMessage, at date: Date) -> [PassiveEvent] {
        defer { backfillBuffer = nil }

        guard let buffer = backfillBuffer, buffer.count > 0 else {
            // Nothing observed for the window: an empty result, not a failure.
            if ack.bufferLength == 0 {
                return []
            }
            return [.error(.observationError(
                "Backfill acknowledged \(ack.bufferLength) bytes but no frames were observed"))]
        }

        guard buffer.count == Int(ack.bufferLength) else {
            return [.error(.observationError(
                "Backfill expected \(ack.bufferLength) bytes, but observed \(buffer.count)"))]
        }

        guard ack.bufferCRC == buffer.crc16 else {
            return [.error(.observationError(
                "Backfill expected CRC \(String(format: "%04x", ack.bufferCRC)), but was \(String(format: "%04x", buffer.crc16))"))]
        }

        guard let timeMessage = lastTimeMessage, let activationDate = activationDate else {
            return [.error(.observationError(
                "Backfill observed before any time frame; cannot date it, dropping"))]
        }

        let subMessages = buffer.glucose
        guard !subMessages.isEmpty else {
            return []
        }

        // The Dexcom app also requests non-glucose (encrypted/telemetry)
        // streams over the backfill characteristic using the same 0x50/0x51
        // opcode. Those streams have valid lengths and CRCs, but their decoded
        // timestamps do not match the ack window.
        guard subMessages.matchesBackfillWindow(ack, requireExactEndpoints: true) else {
            log.default("Ignoring non-glucose backfill stream (ack %{public}@-%{public}@, buffer %{public}@-%{public}@, %d bytes)",
                        String(ack.startTime), String(ack.endTime),
                        String(subMessages.first!.timestamp), String(subMessages.last!.timestamp),
                        buffer.count)
            return []
        }

        // A window spanning a sensor change holds the previous session's
        // readings too. Passive mode can't ask again, so keep the rest.
        let sessionMessages: [GlucoseSubMessage]
        if timeMessage.hasValidSensorSession {
            sessionMessages = subMessages.filter { $0.timestamp >= timeMessage.sessionStartTime }
        } else {
            sessionMessages = subMessages
        }

        let droppedPreSessionCount = subMessages.count - sessionMessages.count
        if droppedPreSessionCount > 0 {
            log.default("Dropped %d backfill reading(s) before session start (%{public}@)",
                        droppedPreSessionCount, String(timeMessage.sessionStartTime))
        }

        guard !sessionMessages.isEmpty else {
            return []
        }

        let glucose = sessionMessages.map {
            Glucose(transmitterID: transmitterID, status: ack.status, glucoseMessage: $0, timeMessage: timeMessage, activationDate: activationDate)
        }

        // The exact window check above already rejects telemetry, so a
        // future-dated entry here is a clock issue: drop it, keep the rest.
        let maxReadDate = date.addingTimeInterval(Self.seededReadingMaxAhead)
        let current = glucose.filter { $0.readDate <= maxReadDate }
        if current.count < glucose.count {
            log.default("Dropped %d future-dated backfill reading(s)", glucose.count - current.count)
        }

        return current.isEmpty ? [] : [.backfill(current)]
    }
}
