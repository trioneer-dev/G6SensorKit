//
//  PassiveTransmitterSession.swift
//  G6SensorKit
//
//  Adapted for G6SensorKit from CGMBLEKit (Transmitter.swift, passive path),
//  originally xDripG5, created by Nathan Racklyeft on 11/22/15.
//  Copyright © 2015 Nathan Racklyeft. (MIT License)
//  Copyright © 2026 Nightscout Foundation. MIT License.
//
//  Adaptations:
//  - As in CGMBLEKit (dec4ff0), control is subscribed only after an observed
//    authenticated, bonded exchange: its CCCD needs an encrypted link.
//  - No auth, no bonding, no commands, no disconnect request. The link
//    drops when the driving client is done, and TransmitterConnection's
//    reconnect loop picks the transmitter up again on its next cycle.
//  - One exception, as in CGMBLEKit's passive mode: while the transmitter's
//    lifetime is unknown (`needsVersionRead`), the version (0x4a) is asked
//    once, after an authenticated, bonded exchange and a glucose frame have
//    been observed. Its lifetime is the only sign of an Anubis transmitter,
//    whose longer sessions are otherwise cut at 10 days.
//
//  Apart from that one version request, a passive session never writes to
//  the transmitter. It connects,
//  subscribes to authentication, then to control and backfill once the other
//  client has authenticated, and decodes the notification traffic another client on the same
//  phone (the Dexcom app, or the transmitter's bonded session) generates.
//  iOS shares the system-level connection between apps, so the Dexcom app's
//  five-minute polling drives the exchange and this session observes it.
//
//  Because nothing here writes, passive mode cannot start or stop sessions,
//  calibrate, read battery status, or request backfill.
//

import Foundation
import CoreBluetooth
import os.log


public final class PassiveTransmitterSession: TransmitterSessioning {

    /// The ID of the transmitter to connect to
    public var ID: String {
        return id.id
    }

    private var id: TransmitterID

    public weak var delegate: TransmitterSessionDelegate?

    /// Frames are decoded on the Bluetooth queue while `retarget` swaps the
    /// handler from the caller's thread, so every access goes through here.
    private let handler: Locked<PassiveMessageHandler>

    private let log = OSLog(category: "PassiveTransmitterSession")

    let connection: TransmitterConnection

    private let delegateQueue = DispatchQueue(label: "org.nightscout.G6SensorKit.passiveSessionDelegateQueue", qos: .unspecified)

    /// The live connection's control subscription, made once per connection.
    private struct ControlSubscription {
        weak var peripheralManager: PeripheralManager?
        var isSubscribed = false
    }

    private let controlSubscription = Locked(ControlSubscription())

    /// Ask the transmitter's version once (see the header). The manager sets
    /// it while the lifetime is unknown; a reply clears it.
    public var needsVersionRead: Bool {
        get { lockedNeedsVersionRead.value }
        set { lockedNeedsVersionRead.value = newValue }
    }
    private let lockedNeedsVersionRead = Locked(false)
    private let versionReadInFlight = Locked(false)

    /// - Parameter activationDate: the persisted transmitter start date.
    /// - Parameter sessionStartDate: the persisted sensor session start. With
    ///   the activation it dates a glucose frame seen before any time frame,
    ///   if that gives a plausible date (see `PassiveMessageHandler`).
    /// - Parameter previous: a stopped session whose connection this one takes over.
    public init(id: String, peripheralIdentifier: UUID? = nil, activationDate: Date? = nil, sessionStartDate: Date? = nil, reusingConnectionOf previous: (any TransmitterSessioning)? = nil) {
        self.id = TransmitterID(id: id)
        self.handler = Locked(PassiveMessageHandler(transmitterID: id, activationDate: activationDate, sessionStartDate: sessionStartDate))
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
        handler.value = PassiveMessageHandler(transmitterID: newID)
        connection.peripheralIdentifier = nil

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

    // MARK: - Event forwarding

    private func forward(_ events: [PassiveEvent]) {
        guard !events.isEmpty else {
            return
        }

        delegateQueue.async {
            for event in events {
                switch event {
                case .observedAuthentication(let isAuthenticated, let isBonded):
                    self.log.default("Observed authentication exchange (authenticated: %{public}@, bonded: %{public}@)",
                                     String(describing: isAuthenticated), String(describing: isBonded))
                case .transmitterTime(let activationDate):
                    self.delegate?.transmitterSession(self, didReadTransmitterTime: activationDate)
                case .glucose(let glucose):
                    self.delegate?.transmitterSession(self, didRead: glucose)
                case .backfill(let glucose):
                    self.delegate?.transmitterSession(self, didReadBackfill: glucose)
                case .transmitterVersion(let message):
                    self.delegate?.transmitterSession(self, didReadTransmitterVersion: message)
                case .unknown(let data):
                    self.delegate?.transmitterSession(self, didReadUnknownData: data)
                case .error(let error):
                    // A frame this session could not use — seen before a time
                    // frame, or a partial backfill — says nothing about the
                    // link, which the other client is still driving. Reporting
                    // it as a session error would flip the UI to searching
                    // and raise CGM errors in the host while all is well.
                    self.log.error("Observation: %{public}@", String(describing: error))
                }
            }
        }
    }
}


extension PassiveTransmitterSession: TransmitterConnectionDelegate {

    func transmitterConnection(_ connection: TransmitterConnection, peripheralManager: PeripheralManager, isReadyWithError error: Error?) {
        handler.mutate { $0.resetBackfillBuffer() }

        if let error = error {
            delegateQueue.async {
                self.delegate?.transmitterSession(self, didError: error)
            }
            return
        }

        delegateQueue.async {
            self.delegate?.transmitterSessionDidConnect(self)
        }

        controlSubscription.value = ControlSubscription(peripheralManager: peripheralManager)

        peripheralManager.perform { (peripheral) in
            do {
                // Subscribe and get out of the way: no writes, no disconnect.
                // Control and backfill wait for an observed authentication.
                try peripheral.listenToCharacteristic(.authentication)
                self.log.default("Listening for another client's session traffic")
            } catch let error {
                self.delegateQueue.async {
                    self.delegate?.transmitterSession(self, didError: error)
                }
            }
        }
    }

    func transmitterConnection(_ connection: TransmitterConnection, shouldConnectPeripheral peripheral: CBPeripheral, advertisementData: [String: Any]) -> Bool {
        // G6/ONE transmitters advertise a name of "DexcomXX", where "XX" is
        // the last two characters of the transmitter ID. Unlike the active
        // session there is no auth handshake to reject a wrong transmitter,
        // so this name match is the only identity check.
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
        // Dexcom advertisement service, and a system-connected peripheral on
        // the user's own phone is virtually always their transmitter, so
        // attempt the connection rather than stranding setup.
        log.default("Peripheral advertised no name; attempting connection anyway (passive mode has no auth check)")
        return true
    }

    func transmitterConnection(_ connection: TransmitterConnection, didUpdatePeripheralIdentifier identifier: UUID?) {
        delegateQueue.async {
            self.delegate?.transmitterSession(self, didUpdatePeripheralIdentifier: identifier)
        }
    }

    func transmitterConnection(_ connection: TransmitterConnection, didReceiveAuthenticationResponse response: Data) {
        var events: [PassiveEvent] = []
        handler.mutate { events = $0.handleAuthentication(response) }
        forward(events)

        let authenticated = events.contains { event in
            if case .observedAuthentication(true, true) = event { return true }
            return false
        }
        if authenticated {
            subscribeToControl()
        }
    }

    /// The control and backfill CCCDs need the encrypted link the other client's bonded
    /// login sets up; subscribing earlier can start pairing or fail.
    private func subscribeToControl() {
        var manager: PeripheralManager?
        controlSubscription.mutate { subscription in
            guard !subscription.isSubscribed else { return }
            subscription.isSubscribed = true
            manager = subscription.peripheralManager
        }
        manager?.perform { (peripheral) in
            do {
                try peripheral.listenToCharacteristic(.control)
                try peripheral.listenToCharacteristic(.backfill)
                self.log.default("Subscribed to control and backfill after observed authentication")
            } catch let error {
                self.log.error("Control subscription failed: %{public}@", String(describing: error))
                self.controlSubscription.mutate { $0.isSubscribed = false }
            }
        }
    }

    func transmitterConnection(_ connection: TransmitterConnection, didReceiveControlResponse response: Data) {
        var events: [PassiveEvent] = []
        handler.mutate { events = $0.handleControl(response) }
        forward(events)

        let sawGlucose = events.contains { event in
            if case .glucose = event { return true }
            return false
        }
        if sawGlucose {
            readVersionIfNeeded()
        }
    }

    /// The one write of a passive session: after a glucose frame, so the
    /// other client has had its reading and the link is the encrypted one
    /// its bonded login set up. The reply also reaches the other client,
    /// which sees a version message it did not ask for.
    private func readVersionIfNeeded() {
        guard needsVersionRead else { return }
        var manager: PeripheralManager?
        controlSubscription.mutate { subscription in
            if subscription.isSubscribed {
                manager = subscription.peripheralManager
            }
        }
        guard let manager = manager else { return }
        var start = false
        versionReadInFlight.mutate { inFlight in
            start = !inFlight
            inFlight = true
        }
        guard start else { return }

        manager.perform { (peripheral) in
            defer { self.versionReadInFlight.value = false }
            do {
                let message: TransmitterVersionRxMessage = try peripheral.writeMessage(TransmitterVersionTxMessage(), for: .control)
                self.needsVersionRead = false
                self.log.default("Read the transmitter version once (lifetime %{public}@ days)", String(message.transmitterExpiryInDays))
                self.forward([.transmitterVersion(message)])
            } catch let error {
                // The other client may hang up first: try again next cycle.
                self.log.error("Version read failed: %{public}@", String(describing: error))
            }
        }
    }

    func transmitterConnection(_ connection: TransmitterConnection, didReceiveBackfillResponse response: Data) {
        handler.mutate { $0.handleBackfill(response) }
    }
}


extension PassiveTransmitterSession: CustomDebugStringConvertible {
    public var debugDescription: String {
        return [
            "## PassiveTransmitterSession",
            String(reflecting: connection),
        ].joined(separator: "\n")
    }
}
