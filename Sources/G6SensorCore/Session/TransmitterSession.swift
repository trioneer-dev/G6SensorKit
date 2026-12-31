//
//  TransmitterSession.swift
//  G6SensorKit
//
//  Adapted for G6SensorKit from CGMBLEKit (Transmitter.swift),
//  originally xDripG5, created by Nathan Racklyeft on 11/22/15.
//  Copyright © 2015 Nathan Racklyeft. All rights reserved. (MIT License)
//
//  Adaptations (behavioural reference: xDrip4iOS — no code copied):
//  - Active/native mode: this session owns the transmitter. The passive
//    "observe another app's session" mode lives separately in
//    PassiveTransmitterSession.
//  - Per-connection flow follows the Firefly ordering: authenticate →
//    bond if needed → subscribe control + backfill → time → pending
//    commands (session stop / session start / calibrate / reset) →
//    battery (when requested) → glucose → backfill request (when
//    requested) → transmitter version → backfill decode → disconnect.
//  - Backfill is actively requested for a caller-supplied window; the
//    frames stream in behind the acknowledgement and are decoded last.
//  - Pairing keep-alive window is 60 s, giving the user time to accept
//    the iOS pairing prompt.
//

import Foundation
import CoreBluetooth
import os.log


/// The surface shared by the active (`TransmitterSession`) and passive
/// (`PassiveTransmitterSession`) sessions, so the integration layer can hold
/// either without knowing which one is driving the radio.
/// The connection a session owns, for handing over to its replacement.
func ownedConnection(of session: (any TransmitterSessioning)?) -> TransmitterConnection? {
    switch session {
    case let active as TransmitterSession:
        return active.connection
    case let passive as PassiveTransmitterSession:
        return passive.connection
    default:
        return nil
    }
}

public protocol TransmitterSessioning: AnyObject {
    /// The ID of the transmitter the session connects to.
    var ID: String { get }

    /// Called on a private background queue. It is the responsibility of the
    /// client to ensure thread-safety.
    var delegate: TransmitterSessionDelegate? { get set }

    /// The known peripheral identifier; persist it to skip rediscovery.
    var peripheralIdentifier: UUID? { get set }

    /// Starts (or resumes) looking for the transmitter. Idempotent.
    func start()

    /// Stops the reconnect loop and drops any live connection.
    func stop()

    /// Points the session at a different transmitter, keeping the existing
    /// connection and its central manager.
    func retarget(id: String)
}

/// These methods are called on a private background queue. It is the responsibility of the client to ensure thread-safety.
public protocol TransmitterSessionDelegate: AnyObject {
    func transmitterSessionDidConnect(_ session: any TransmitterSessioning)

    func transmitterSession(_ session: any TransmitterSessioning, didError error: Error)

    func transmitterSession(_ session: any TransmitterSessioning, didRead glucose: Glucose)

    func transmitterSession(_ session: any TransmitterSessioning, didReadBackfill glucose: [Glucose])

    func transmitterSession(_ session: any TransmitterSessioning, didReadTransmitterVersion message: TransmitterVersionRxMessage)

    func transmitterSession(_ session: any TransmitterSessioning, didReadBattery message: BatteryStatusRxMessage)

    /// The transmitter's clock was read, which means authentication
    /// succeeded — or, in a passive session, that another client's time read
    /// was observed. Reported separately from glucose because a stopped or
    /// failed sensor produces no usable reading, and the app still needs to
    /// know it is talking to the transmitter.
    func transmitterSession(_ session: any TransmitterSessioning, didReadTransmitterTime activationDate: Date)

    func transmitterSession(_ session: any TransmitterSessioning, didReadUnknownData data: Data)

    /// The known peripheral identifier changed; persist it.
    func transmitterSession(_ session: any TransmitterSessioning, didUpdatePeripheralIdentifier identifier: UUID?)

    /// A bond request was sent; the user must accept the iOS pairing prompt
    /// within the keep-alive window (~60 s). Active sessions only — a
    /// passive session never writes, so it never bonds.
    func transmitterSessionDidRequestBond(_ session: any TransmitterSessioning)

    /// The transmitter needs a bond, but bonding is off (`bondingAllowed`):
    /// the session dropped the link without asking and tries again at the
    /// next connection.
    func transmitterSessionDidDeferBond(_ session: any TransmitterSessioning)
}

/// These methods are called on a private background queue. It is the responsibility of the client to ensure thread-safety.
public protocol TransmitterCommandSource: AnyObject {
    func dequeuePendingCommand(for session: any TransmitterSessioning) -> Command?

    func transmitterSession(_ session: any TransmitterSessioning, didFail command: Command, with error: Error)

    func transmitterSession(_ session: any TransmitterSessioning, didComplete command: Command, response: TransmitterRxMessage?)
}

public enum TransmitterError: Error {
    case authenticationError(String)
    case controlError(String)
    case observationError(String)
}

extension TransmitterError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .authenticationError(let description):
            return description
        case .controlError(let description):
            return description
        case .observationError(let description):
            return description
        }
    }
}


public final class TransmitterSession: TransmitterSessioning, TransmitterConnectionDelegate {

    /// Seconds the transmitter is asked to keep the link alive while the user
    /// responds to the iOS pairing prompt.
    static let pairingKeepAliveSeconds: UInt8 = 60

    /// How long to wait for the authentication reply.
    ///
    /// CGMBLEKit's per-command default is two seconds. Field logs show the
    /// transmitter holding the connection open for fifteen and answering
    /// after more than two under load, so the exchange was being abandoned
    /// while the reply was still in flight — reported as a protocol failure
    /// when it was only impatience. Ten seconds sits inside the window the
    /// transmitter actually offers, leaving room for the rest of the flow.
    static let authTimeout: TimeInterval = 10

    /// The ID of the transmitter to connect to
    public var ID: String {
        return id.id
    }

    private var id: TransmitterID

    public weak var delegate: TransmitterSessionDelegate?

    public weak var commandSource: TransmitterCommandSource?

    /// When set, the next connection cycle reads the transmitter version
    /// (firmware + reported expiry, i.e. Anubis detection).
    public var shouldReadTransmitterVersion: Bool {
        get { lockedShouldReadVersion.value }
        set { lockedShouldReadVersion.value = newValue }
    }
    private let lockedShouldReadVersion: Locked<Bool> = Locked(true)

    /// When set, the next connection cycle reads battery status.
    public var shouldReadBattery: Bool {
        get { lockedShouldReadBattery.value }
        set { lockedShouldReadBattery.value = newValue }
    }
    private let lockedShouldReadBattery: Locked<Bool> = Locked(false)

    /// The slot to authenticate on; applies from the next connection.
    public var slot: TransmitterSlot {
        get { lockedSlot.value }
        set { lockedSlot.value = newValue }
    }
    private let lockedSlot: Locked<TransmitterSlot> = Locked(.default)

    /// Off: a connection that needs a bond drops the link instead of asking.
    /// The pairing prompt shows on a watch only while the app is in front.
    public var bondingAllowed: Bool {
        get { lockedBondingAllowed.value }
        set { lockedBondingAllowed.value = newValue }
    }
    private let lockedBondingAllowed: Locked<Bool> = Locked(true)

    /// When set, the next connection cycle requests backfill for the window.
    /// Cleared after delivery, after invalid data, or after repeated
    /// incomplete transfers; see `finishBackfill`.
    public var requestedBackfillWindow: DateInterval? {
        get { lockedBackfillWindow.value }
        set { lockedBackfillWindow.value = newValue }
    }
    private let lockedBackfillWindow: Locked<DateInterval?> = Locked(nil)

    /// Frames arrive on the manager queue while the drain waits on the
    /// session queue, so both go through `backfillLock`.
    private var backfillBuffer: GlucoseBackfillFrameBuffer?
    private let backfillLock = NSCondition()

    /// Top-up wait at the end of the cycle; must stay inside the ~15s the
    /// transmitter holds the link open.
    static let backfillFrameTimeout: TimeInterval = 5

    /// When glucose was last read. The transmitter stays reachable for a few
    /// seconds after a finished cycle, so the phone connects to it once more.
    private let lockedGlucoseReadAt: Locked<Date?> = Locked(nil)

    /// A connection this soon after a reading belongs to the same wake of
    /// the transmitter. Its next wake is five minutes later.
    static let sameWakeInterval: TimeInterval = 20

    static func isSameWake(lastGlucoseRead: Date?, now: Date) -> Bool {
        guard let lastGlucoseRead = lastGlucoseRead else {
            return false
        }
        return (0..<sameWakeInterval).contains(now.timeIntervalSince(lastGlucoseRead))
    }

    private let log = OSLog(category: "TransmitterSession")

    let connection: TransmitterConnection

    private let delegateQueue = DispatchQueue(label: "org.nightscout.G6SensorKit.sessionDelegateQueue", qos: .unspecified)

    /// - Parameter previous: a stopped session whose connection, and central
    ///   manager, this one takes over; two would share a restore identifier.
    public init(id: String, peripheralIdentifier: UUID? = nil, reusingConnectionOf previous: (any TransmitterSessioning)? = nil) {
        self.id = TransmitterID(id: id)
        self.connection = ownedConnection(of: previous) ?? TransmitterConnection(peripheralIdentifier: peripheralIdentifier)

        connection.delegate = self
    }

    /// Starts (or resumes) looking for the transmitter. Idempotent.
    public func start() {
        connection.stayConnected = true
        connection.scanForPeripheral()
    }

    /// Stops the reconnect loop and drops any live connection.
    public func stop() {
        connection.stayConnected = false
        connection.disconnect()
    }

    /// Points this session at a different transmitter, keeping the existing
    /// connection and its central manager.
    public func retarget(id newID: String) {
        log.default("Retargeting session to transmitter %{public}@", newID)

        connection.stayConnected = false
        connection.disconnect()

        self.id = TransmitterID(id: newID)
        connection.peripheralIdentifier = nil

        backfillLock.lock()
        backfillBuffer = nil
        backfillLock.unlock()

        requestedBackfillWindow = nil
        lockedIncompleteBackfill.value = nil
        lockedGlucoseReadAt.value = nil
        shouldReadBattery = true
        shouldReadTransmitterVersion = true

        start()
    }

    public var peripheralIdentifier: UUID? {
        get {
            return connection.peripheralIdentifier
        }
        set {
            connection.peripheralIdentifier = newValue
        }
    }

    // MARK: - TransmitterConnectionDelegate

    func transmitterConnection(_ connection: TransmitterConnection, peripheralManager: PeripheralManager, isReadyWithError error: Error?) {
        if let error = error {
            delegateQueue.async {
                self.delegate?.transmitterSession(self, didError: error)
            }
            return
        }

        // The transmitter shuts down in a moment: an authentication begun
        // now only times out.
        if Self.isSameWake(lastGlucoseRead: lockedGlucoseReadAt.value, now: Date()) {
            log.default("Connected again in the same wake of the transmitter; nothing to do")
            peripheralManager.perform { peripheral in
                peripheral.disconnect()
            }
            return
        }

        delegateQueue.async {
            self.delegate?.transmitterSessionDidConnect(self)
        }

        peripheralManager.perform { (peripheral) in
            do {
                // The transmitter answers the authentication exchange with
                // indications on the auth characteristic, not with read
                // responses. Notifications must therefore be enabled before
                // the request is written, or readMessage's readValue returns
                // nothing and the exchange times out. This mirrors xDrip's
                // sequence (subscribe, wait for the notification state to
                // apply, then send AuthRequestTx).
                self.log.debug("Subscribing to authentication characteristic")
                try peripheral.setNotifyValue(true, for: .authentication, timeout: Self.authTimeout)

                let slot = self.slot
                self.log.debug("Authenticating with transmitter on slot %d", Int(slot.rawValue))
                let started = Date()
                let status = try peripheral.authenticate(id: self.id, slot: slot)
                self.log.default("Authenticated on slot %d in %{public}@s (bonded: %{public}@)",
                                 Int(slot.rawValue),
                                 String(format: "%.1f", Date().timeIntervalSince(started)),
                                 String(describing: status.isBonded))

                if !status.isBonded {
                    guard self.bondingAllowed else {
                        self.log.default("Not bonding now: waiting until the app is open, for the pairing prompt")
                        peripheral.disconnect()
                        self.delegateQueue.async {
                            self.delegate?.transmitterSessionDidDeferBond(self)
                        }
                        return
                    }

                    self.log.debug("Requesting bond")
                    try peripheral.requestBond(keepAliveSeconds: Self.pairingKeepAliveSeconds)

                    self.log.debug("Bonding request sent. Waiting for user to respond.")
                    self.delegateQueue.async {
                        self.delegate?.transmitterSessionDidRequestBond(self)
                    }
                }

                try peripheral.enableNotify(shouldWaitForBond: !status.isBonded)
                defer {
                    self.log.debug("Initiating a disconnect")
                    peripheral.disconnect()
                }

                // Subscribe to backfill before any request that could produce
                // backfill traffic.
                try peripheral.listenToCharacteristic(.backfill)

                self.log.debug("Reading time")
                let timeMessage = try peripheral.readTimeMessage()

                let activationDate = Date(timeIntervalSinceNow: -TimeInterval(timeMessage.currentTime))
                self.log.debug("Determined activation date: %@", String(describing: activationDate))

                self.delegateQueue.async {
                    self.delegate?.transmitterSession(self, didReadTransmitterTime: activationDate)
                }

                while let command = self.commandSource?.dequeuePendingCommand(for: self) {
                    self.log.debug("Sending command: %@", String(describing: command))
                    do {
                        let response = try peripheral.sendCommand(command, activationDate: activationDate)

                        if let start = response as? SessionStartRxMessage {
                            // Logged for diagnosis, but not treated as a
                            // verdict. A transmitter activated two minutes
                            // earlier answered with the code xDrip labels
                            // "end of life" and then went straight into
                            // warm-up, so the session had in fact started.
                            // Whether a session is running is decided from
                            // the transmitter's own state, not from here.
                            self.log.default("Session start response: status=%{public}@ received=%{public}@ (%{public}@)",
                                             String(describing: start.status),
                                             String(describing: start.received),
                                             String(describing: SessionStartResponse(rawValue: start.received)))
                        } else if let stop = response as? SessionStopRxMessage {
                            self.log.default("Session stop response: status=%{public}@", String(describing: stop.status))
                        } else if response is CalibrateGlucoseRxMessage {
                            self.log.default("Calibration accepted by transmitter")
                        }

                        self.commandSource?.transmitterSession(self, didComplete: command, response: response)
                    } catch let error {
                        self.commandSource?.transmitterSession(self, didFail: command, with: error)
                    }
                }

                if self.shouldReadBattery {
                    self.log.debug("Reading battery status")
                    if let batteryMessage = try? peripheral.readBatteryStatus() {
                        if batteryMessage.hasPlausibleVoltage {
                            self.shouldReadBattery = false
                            self.delegateQueue.async {
                                self.delegate?.transmitterSession(self, didReadBattery: batteryMessage)
                            }
                        } else {
                            self.log.default("Ignoring implausible battery read (A %d, B %d, resist %d); will retry next cycle",
                                             Int(batteryMessage.voltageA), Int(batteryMessage.voltageB), Int(batteryMessage.resist))
                        }
                    }
                }

                self.log.debug("Reading glucose")
                let glucoseMessage = try peripheral.readGlucose()
                self.lockedGlucoseReadAt.value = Date()

                // Requested before the remaining reads so the frames stream
                // in behind them rather than stalling the connection.
                var backfill: (ack: GlucoseBackfillRxMessage, window: DateInterval)?
                if let window = self.requestedBackfillWindow,
                   CalibrationState(rawValue: glucoseMessage.glucose.state).hasReliableGlucose {
                    if Self.backfillRange(for: window, activationDate: activationDate) == nil {
                        // Maps to no transmitter time (e.g. after a reset); asking again won't help.
                        self.log.error("Backfill window %{public}@ is before activation; dropping it",
                                       String(describing: window))
                        self.clearBackfillWindow(window)
                    } else {
                        self.log.debug("Requesting backfill for %{public}@", String(describing: window))
                        do {
                            if let ack = try self.requestBackfill(window: window, on: peripheral, activationDate: activationDate) {
                                backfill = (ack, window)
                            } else {
                                self.clearBackfillWindow(window)
                            }
                        } catch let error {
                            // Transport failure: keep the window for the next cycle.
                            self.log.error("Backfill request failed: %{public}@", String(describing: error))
                        }
                    }
                }

                self.log.debug("Reading calibration data")
                let calibrationMessage = try? peripheral.readCalibrationData()

                if self.shouldReadTransmitterVersion {
                    // Best-effort: surfaces firmware + transmitter-reported
                    // expiry (Anubis detection) without failing the cycle.
                    self.log.debug("Reading transmitter version")
                    if let versionMessage = try? peripheral.readTransmitterVersion() {
                        self.shouldReadTransmitterVersion = false
                        self.log.default("Transmitter firmware %{public}@, reported lifetime %{public}@ days",
                                         versionMessage.firmwareVersion.map(String.init).joined(separator: "."),
                                         String(describing: versionMessage.transmitterExpiryInDays))
                        self.delegateQueue.async {
                            self.delegate?.transmitterSession(self, didReadTransmitterVersion: versionMessage)
                        }
                    }
                }

                let glucose = Glucose(
                    transmitterID: self.id.id,
                    glucoseMessage: glucoseMessage,
                    timeMessage: timeMessage,
                    calibrationMessage: calibrationMessage,
                    activationDate: activationDate
                )

                self.delegateQueue.async {
                    self.delegate?.transmitterSession(self, didRead: glucose)
                }

                // Uses the window that was requested, even if the property
                // changed since, so acknowledged frames are always drained.
                if let backfill = backfill {
                    self.finishBackfill(window: backfill.window) {
                        try self.drainBackfill(ack: backfill.ack, timeMessage: timeMessage, activationDate: activationDate)
                    }
                }
            } catch let error {
                self.delegateQueue.async {
                    self.delegate?.transmitterSession(self, didError: error)
                }
            }
        }
    }

    func transmitterConnection(_ connection: TransmitterConnection, shouldConnectPeripheral peripheral: CBPeripheral, advertisementData: [String: Any]) -> Bool {
        // G6/ONE transmitters advertise a name of "DexcomXX", where "XX" is
        // the last two characters of the transmitter ID.
        //
        // `peripheral.name` is nil until iOS has connected to the device at
        // least once, so on a fresh install the only identity available is
        // the advertised local name. Checking `peripheral.name` alone means
        // every discovery is rejected and the scan never terminates.
        let advertisedName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let expected = id.id.suffix(2).uppercased()

        if let name = advertisedName ?? peripheral.name {
            let matches = name.suffix(2).uppercased() == expected
            if matches {
                log.default("Matched transmitter %{public}@", name)
            } else {
                log.info("Ignoring peripheral %{public}@ (expected suffix %{public}@)", name, String(expected))
            }
            return matches
        }

        // No name from either source. The scan is already filtered to the
        // Dexcom advertisement service, so this is a transmitter of some
        // kind; attempt it and let the authentication handshake reject it if
        // it belongs to someone else. Refusing here would strand setup.
        log.default("Peripheral advertised no name; attempting connection and letting auth decide")
        return true
    }

    func transmitterConnection(_ connection: TransmitterConnection, didUpdatePeripheralIdentifier identifier: UUID?) {
        delegateQueue.async {
            self.delegate?.transmitterSession(self, didUpdatePeripheralIdentifier: identifier)
        }
    }


    func transmitterConnection(_ connection: TransmitterConnection, didReceiveControlResponse response: Data) {
        // Control responses to this session's own requests are claimed by
        // the peripheral manager's conditions. Anything arriving here is
        // another client's traffic, which an active session has no use for.
    }

    func transmitterConnection(_ connection: TransmitterConnection, didReceiveAuthenticationResponse response: Data) {
        // See didReceiveControlResponse.
    }

    func transmitterConnection(_ connection: TransmitterConnection, didReceiveBackfillResponse response: Data) {
        guard response.count > 2 else {
            return
        }
        backfillLock.lock()
        defer {
            backfillLock.broadcast()
            backfillLock.unlock()
        }

        if response[0] == 1 {
            log.default("Starting new backfill buffer with ID %d", response[1])

            self.backfillBuffer = GlucoseBackfillFrameBuffer(identifier: response[1])
        }

        log.debug("Appending backfill frame: %{public}@", response.hexadecimalString)

        self.backfillBuffer?.append(response)
    }


    // MARK: - Backfill

    /// Waits for the frame stream that follows the acknowledgement.
    private func awaitBackfillFrames(expecting ack: GlucoseBackfillRxMessage) -> GlucoseBackfillFrameBuffer? {
        let deadline = Date(timeIntervalSinceNow: Self.backfillFrameTimeout)

        backfillLock.lock()
        defer { backfillLock.unlock() }

        while true {
            if let buffer = backfillBuffer, buffer.count >= Int(ack.bufferLength) {
                return buffer
            }

            guard backfillLock.wait(until: deadline) else {
                return backfillBuffer
            }
        }
    }

    /// Sends a backfill request for `window` and returns the transmitter's
    /// acknowledgement. The frames themselves arrive afterwards, on the
    /// backfill characteristic; see `drainBackfill`.
    ///
    /// Returns nil when the transmitter reports nothing stored for the window,
    /// which is an empty result rather than a failure.
    /// The window in transmitter time, padded by ±5 minutes so boundary
    /// readings aren't lost. Nil when it maps to no time after activation.
    static func backfillRange(for window: DateInterval, activationDate: Date) -> (start: UInt32, end: UInt32)? {
        let padding = TimeInterval(minutes: 5)
        let start = window.start.addingTimeInterval(-padding).timeIntervalSince(activationDate)
        let end = window.end.addingTimeInterval(padding).timeIntervalSince(activationDate)
        guard end > 0, end <= TimeInterval(UInt32.max) else {
            return nil
        }
        let startTime = UInt32(max(0, start))
        let endTime = UInt32(end)
        return endTime > startTime ? (startTime, endTime) : nil
    }

    private func requestBackfill(window: DateInterval, on peripheral: PeripheralManager, activationDate: Date) throws -> GlucoseBackfillRxMessage? {
        guard let (startTime, endTime) = Self.backfillRange(for: window, activationDate: activationDate) else {
            throw TransmitterError.controlError("Invalid backfill window \(window)")
        }

        backfillLock.lock()
        backfillBuffer = nil
        backfillLock.unlock()

        let ack = try peripheral.requestBackfill(startTime: startTime, endTime: endTime)

        log.default("Backfill acknowledged: %{public}@",
                    "status \(ack.status), backfillStatus \(ack.backfillStatus), id \(ack.identifier), " +
                    "range \(ack.startTime)-\(ack.endTime), length \(ack.bufferLength), " +
                    "crc \(String(format: "%04x", ack.bufferCRC))")

        // Nothing stored for the window: an empty result, not a failure.
        guard ack.bufferLength > 0 else {
            log.default("Transmitter reported no backfill data for the requested window")
            return nil
        }

        return ack
    }

    /// Validates and decodes an active-mode backfill buffer.
    ///
    /// Active backfill requests are built from the last reading's timestamp
    /// (which may predate a sensor change) and padded by ±5 minutes, so readings
    /// from a previous session are filtered out rather than rejecting the batch.
    /// Future-dated readings are dropped one by one for the same reason: the
    /// window check has already established the batch is glucose.
    ///
    /// Throws only when the data is not this window's glucose (CRC or window
    /// mismatch); retrying the same request would get the same answer.
    static func decodeBackfill(
        buffer receivedBuffer: GlucoseBackfillFrameBuffer,
        ack: GlucoseBackfillRxMessage,
        timeMessage: TransmitterTimeRxMessage,
        activationDate: Date,
        transmitterID: String,
        now: Date = Date()
    ) throws -> (glucose: [Glucose], complete: Bool, droppedPreSessionCount: Int, droppedFutureCount: Int, droppedExtraBytes: Int) {
        // Frames past the acknowledged length are not part of this stream.
        let buffer = receivedBuffer.prefix(maxByteCount: Int(ack.bufferLength))
        let droppedExtraBytes = receivedBuffer.count - buffer.count

        // An overlong stream must end the ack on a frame boundary, or the
        // trimmed buffer looks short and would skip the CRC.
        if receivedBuffer.count > Int(ack.bufferLength), buffer.count != Int(ack.bufferLength) {
            throw TransmitterError.observationError(
                "Backfill acknowledged \(ack.bufferLength) bytes, but \(receivedBuffer.count) arrived and the acknowledged length ends mid-frame")
        }

        guard buffer.count > 0 else {
            throw TransmitterError.observationError(
                "Backfill acknowledged \(ack.bufferLength) bytes but no frames arrived")
        }

        let complete = buffer.count == Int(ack.bufferLength)

        if complete {
            guard ack.bufferCRC == buffer.crc16 else {
                throw TransmitterError.observationError(
                    "Backfill expected CRC \(String(format: "%04x", ack.bufferCRC)), but was \(String(format: "%04x", buffer.crc16))")
            }
        }

        let subMessages = buffer.glucose
        guard !subMessages.isEmpty else {
            return ([], complete, 0, 0, droppedExtraBytes)
        }

        guard subMessages.matchesBackfillWindow(ack, requireExactEndpoints: false) else {
            throw TransmitterError.observationError(
                "Backfill time interval not reflected in glucose: \(ack.startTime)-\(ack.endTime), buffer: \(subMessages.first!.timestamp)-\(subMessages.last!.timestamp)")
        }

        let sessionMessages: [GlucoseSubMessage]
        if timeMessage.hasValidSensorSession {
            sessionMessages = subMessages.filter { $0.timestamp >= timeMessage.sessionStartTime }
        } else {
            sessionMessages = subMessages
        }
        let droppedPreSessionCount = subMessages.count - sessionMessages.count

        let decoded = sessionMessages.map {
            Glucose(transmitterID: transmitterID, status: ack.status, glucoseMessage: $0, timeMessage: timeMessage, activationDate: activationDate)
        }

        let maxReadDate = now.addingTimeInterval(PassiveMessageHandler.seededReadingMaxAhead)
        let glucose = decoded.filter { $0.readDate <= maxReadDate }
        let droppedFutureCount = decoded.count - glucose.count

        return (glucose, complete, droppedPreSessionCount, droppedFutureCount, droppedExtraBytes)
    }

    /// Incomplete transfers are retried this many times before the window is
    /// dropped, so a transmitter that keeps cutting the stream short can't
    /// cause a request every cycle forever.
    static let maxIncompleteBackfillAttempts = 3

    /// Incomplete attempts so far, keyed by window start: the manager moves
    /// the end forward each cycle while the gap stays the same.
    private let lockedIncompleteBackfill: Locked<(start: Date, attempts: Int)?> = Locked(nil)

    /// Runs `drain` and decides whether `window` is requested again. Only an
    /// incomplete transfer is retried; invalid data is final for the window.
    /// Clears `window` and its retry count, unless the manager has queued a
    /// different gap meanwhile.
    private func clearBackfillWindow(_ window: DateInterval) {
        lockedIncompleteBackfill.value = nil
        lockedBackfillWindow.mutate { current in
            if current?.start == window.start { current = nil }
        }
    }

    private func finishBackfill(window: DateInterval, drain: () throws -> Bool) {
        let clearWindow = { self.clearBackfillWindow(window) }

        do {
            if try drain() {
                clearWindow()
                return
            }
        } catch let error {
            log.error("Backfill rejected, not retrying: %{public}@", String(describing: error))
            clearWindow()
            delegateQueue.async {
                self.delegate?.transmitterSession(self, didError: error)
            }
            return
        }

        let attempts = lockedIncompleteBackfill.mutate { state in
            let previous = state?.start == window.start ? state?.attempts ?? 0 : 0
            state = (window.start, previous + 1)
        }?.attempts ?? 1

        guard attempts >= Self.maxIncompleteBackfillAttempts else {
            log.default("Backfill incomplete (attempt %d of %d); will retry next cycle",
                        attempts, Self.maxIncompleteBackfillAttempts)
            return
        }

        clearWindow()
        let error = TransmitterError.observationError(
            "Backfill still incomplete after \(attempts) attempts; giving up on \(window)")
        log.error("%{public}@", String(describing: error))
        delegateQueue.async {
            self.delegate?.transmitterSession(self, didError: error)
        }
    }

    /// Decodes what arrived and delivers it. `append` rejects out-of-sequence
    /// frames, so a short buffer is a prefix rather than one with holes, and a
    /// partial recovery is delivered instead of discarded.
    ///
    /// Returns whether the whole buffer arrived; false is worth a retry.
    /// Throws when the data is invalid, which a retry would not change.
    private func drainBackfill(ack: GlucoseBackfillRxMessage, timeMessage: TransmitterTimeRxMessage, activationDate: Date) throws -> Bool {
        defer {
            backfillLock.lock()
            backfillBuffer = nil
            backfillLock.unlock()
        }

        guard let buffer = awaitBackfillFrames(expecting: ack), buffer.count > 0 else {
            log.default("Backfill acknowledged %{public}@ bytes but no frames arrived", String(ack.bufferLength))
            return false
        }

        let result = try Self.decodeBackfill(
            buffer: buffer,
            ack: ack,
            timeMessage: timeMessage,
            activationDate: activationDate,
            transmitterID: id.id
        )

        if !result.complete {
            // CRC covers the whole buffer, so it cannot check a prefix.
            log.default("Backfill incomplete: %{public}@ of %{public}@ bytes; delivering what arrived",
                        String(buffer.count), String(ack.bufferLength))
        }

        if result.droppedExtraBytes > 0 {
            log.default("Ignored %{public}@ backfill byte(s) past the acknowledged length",
                        String(result.droppedExtraBytes))
        }

        if result.droppedPreSessionCount > 0 {
            log.default("Dropped %{public}@ backfill reading(s) before session start (%{public}@)",
                        String(result.droppedPreSessionCount), String(timeMessage.sessionStartTime))
        }

        if result.droppedFutureCount > 0 {
            log.default("Dropped %{public}@ future-dated backfill reading(s)",
                        String(result.droppedFutureCount))
        }

        if !result.glucose.isEmpty {
            log.default("Backfill delivered %{public}@ readings", String(result.glucose.count))

            delegateQueue.async {
                self.delegate?.transmitterSession(self, didReadBackfill: result.glucose)
            }
        }

        return result.complete
    }
}

extension TransmitterSession: CustomDebugStringConvertible {
    public var debugDescription: String {
        return [
            "## TransmitterSession",
            String(reflecting: connection),
        ].joined(separator: "\n")
    }
}


// MARK: - Helpers
fileprivate extension PeripheralManager {
    func authenticate(id: TransmitterID, slot: TransmitterSlot) throws -> AuthChallengeRxMessage {
        let authMessage = AuthRequestTxMessage(slot: slot)

        guard let expectedTokenHash = id.computeHash(of: authMessage.singleUseToken) else {
            throw TransmitterError.authenticationError("Failed to compute token hash for transmitter ID")
        }

        // Only accept the reply that answers this token. A value cached from
        // an earlier exchange parses as a valid response but carries the
        // previous token's hash, and would otherwise look like a rejection.
        let authResponse: AuthRequestRxMessage
        do {
            authResponse = try writeMessage(
                authMessage,
                for: .authentication,
                expecting: AuthRequestRxMessage.self,
                matching: { $0.tokenHash == expectedTokenHash },
                timeout: TransmitterSession.authTimeout
            )
        } catch let error {
            throw TransmitterError.authenticationError(
                "No reply to our auth token \(authMessage.singleUseToken.hexadecimalString) "
                + "(expected hash \(expectedTokenHash.hexadecimalString)): \(error)"
            )
        }

        guard let challengeHash = id.computeHash(of: authResponse.challenge) else {
            throw TransmitterError.authenticationError("Failed to compute challenge hash for transmitter ID")
        }

        let challengeResponse: AuthChallengeRxMessage
        do {
            challengeResponse = try writeMessage(
                AuthChallengeTxMessage(challengeHash: challengeHash),
                for: .authentication,
                expecting: AuthChallengeRxMessage.self,
                matching: { _ in true },
                timeout: TransmitterSession.authTimeout
            )
        } catch let error {
            throw TransmitterError.authenticationError("Error exchanging challenge response: \(error)")
        }

        guard challengeResponse.isAuthenticated else {
            throw TransmitterError.authenticationError(
                "Transmitter rejected the challenge (bonded: \(challengeResponse.isBonded)) — "
                + "this usually means the transmitter ID is not the one printed on this transmitter"
            )
        }

        return challengeResponse
    }

    func requestBond(keepAliveSeconds: UInt8) throws {
        do {
            try writeMessage(KeepAliveTxMessage(time: keepAliveSeconds), for: .authentication)
        } catch let error {
            throw TransmitterError.authenticationError("Error writing keep-alive for bond: \(error)")
        }

        do {
            try writeMessage(BondRequestTxMessage(), for: .authentication)
        } catch let error {
            throw TransmitterError.authenticationError("Error writing bond request: \(error)")
        }
    }

    func enableNotify(shouldWaitForBond: Bool = false) throws {
        do {
            if shouldWaitForBond {
                // Cover the pairing keep-alive window so the user has time
                // to accept the iOS pairing prompt.
                try setNotifyValue(true, for: .control, timeout: TimeInterval(TransmitterSession.pairingKeepAliveSeconds))
            } else {
                try setNotifyValue(true, for: .control)
            }
        } catch let error {
            throw TransmitterError.controlError("Error enabling notification: \(error)")
        }
    }

    func readTimeMessage() throws -> TransmitterTimeRxMessage {
        do {
            return try writeMessage(TransmitterTimeTxMessage(), for: .control)
        } catch let error {
            throw TransmitterError.controlError("Error getting time: \(error)")
        }
    }

    /// - Throws: TransmitterError.controlError
    func sendCommand(_ command: Command, activationDate: Date) throws -> TransmitterRxMessage {
        do {
            switch command {
            case .startSensor(let date, let sensorCode):
                let startTime = UInt32(date.timeIntervalSince(activationDate))
                let secondsSince1970 = UInt32(date.timeIntervalSince1970)
                return try writeMessage(SessionStartTxMessage(startTime: startTime, secondsSince1970: secondsSince1970, sensorCode: sensorCode), for: .control)
            case .stopSensor(let date):
                let stopTime = UInt32(date.timeIntervalSince(activationDate))
                return try writeMessage(SessionStopTxMessage(stopTime: stopTime), for: .control)
            case .calibrateSensor(let glucoseMgDL, let date):
                let glucoseValue = UInt16(glucoseMgDL.rounded())
                let time = UInt32(date.timeIntervalSince(activationDate))
                return try writeMessage(CalibrateGlucoseTxMessage(time: time, glucose: glucoseValue), for: .control)
            case .resetTransmitter:
                return try writeMessage(ResetTxMessage(), for: .control)
            }
        } catch let error {
            throw TransmitterError.controlError("Error during \(command): \(error)")
        }
    }

    func readGlucose() throws -> GlucoseRxMessage {
        do {
            return try writeMessage(GlucoseG6TxMessage(), for: .control)
        } catch let error {
            throw TransmitterError.controlError("Error getting glucose: \(error)")
        }
    }

    func readCalibrationData() throws -> CalibrationDataRxMessage {
        do {
            return try writeMessage(CalibrationDataTxMessage(), for: .control)
        } catch let error {
            throw TransmitterError.controlError("Error getting calibration data: \(error)")
        }
    }

    func readBatteryStatus() throws -> BatteryStatusRxMessage {
        do {
            return try writeMessage(BatteryStatusTxMessage(), for: .control)
        } catch let error {
            throw TransmitterError.controlError("Error getting battery status: \(error)")
        }
    }

    func readTransmitterVersion() throws -> TransmitterVersionRxMessage {
        do {
            return try writeMessage(TransmitterVersionTxMessage(), for: .control)
        } catch let error {
            throw TransmitterError.controlError("Error getting transmitter version: \(error)")
        }
    }

    /// The backfill stream must complete before the acknowledgement arrives
    /// on the control characteristic, so this write uses a generous timeout.
    func requestBackfill(startTime: UInt32, endTime: UInt32) throws -> GlucoseBackfillRxMessage {
        do {
            return try writeMessage(
                GlucoseBackfillTxMessage(byte1: 5, byte2: 2, identifier: 0, startTime: startTime, endTime: endTime),
                for: .control,
                timeout: 30
            )
        } catch let error {
            throw TransmitterError.controlError("Error requesting backfill: \(error)")
        }
    }

    func disconnect() {
        do {
            try setNotifyValue(false, for: .control)
            try writeMessage(DisconnectTxMessage(), for: .control)
        } catch {
        }
    }
}
