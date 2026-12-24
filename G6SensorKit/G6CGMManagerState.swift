//
//  G6CGMManagerState.swift
//  G6SensorKit
//
//  Copyright © 2026 Nightscout Foundation. MIT License.
//
//  Persistence conventions follow LibreLoop's state layer: schema-migration
//  key fallbacks, numeric-width bridging (UserDefaults cannot hold UInt16),
//  bounded collections, and sparse writes. No secrets are stored here.
//

import Foundation
import G6SensorCore

/// How far setup got. Persisted so an interrupted setup resumes where the
/// user left off instead of restarting from the introduction — the
/// coordinator is rebuilt whenever the host re-presents the UI, so this
/// cannot live in memory.
public enum G6SetupStep: String {
    case transmitterID
    case connectionMode
    case placement
    case sensorCode
    case pairing
    case warmup
}

public struct G6CGMManagerState: RawRepresentable {
    public typealias RawValue = [String: Any]

    public static let version = 1

    /// Stock G6 warm-up; Anubis-modded transmitters warm up faster.
    public static let stockWarmupPeriod: TimeInterval = .hours(2)
    public static let anubisWarmupPeriod: TimeInterval = .minutes(50)

    /// Stock G6 transmitter lifetime; Anubis reports 180 days.
    public static let stockTransmitterLifetime: TimeInterval = .hours(24 * 100)
    public static let anubisTransmitterLifetime: TimeInterval = .hours(24 * 180)

    /// Cap on readings persisted in rawState (in-memory list may be longer).
    static let recentReadingsPersistenceCap = 12

    public var transmitterID: String

    /// Persisted so the peripheral can be re-acquired without a fresh scan
    /// after each app launch.
    public var peripheralIdentifier: UUID?

    public var transmitterStartDate: Date?

    public var sensorStartDate: Date?

    /// The factory sensor code entered for the current session, if any.
    public var sensorCode: String?

    public var shouldSyncToRemoteService: Bool

    /// Passive mode observes the Dexcom app's session instead of owning the
    /// transmitter: no auth, no bonding, no commands, no active reads. Direct
    /// (active) mode is the default; passive is chosen by the user or by
    /// migration from CGMBLEKit, which ran passive-only.
    public var passiveModeEnabled: Bool

    /// The slot chosen for direct mode. See `effectiveTransmitterSlot`.
    public var transmitterSlot: TransmitterSlot

    /// Transmitter-reported lifetime in days (90 stock, 180 Anubis); nil until
    /// the first version-rx frame arrives.
    public var transmitterExpiryInDays: UInt16?

    /// User-configured session length; honored only for Anubis.
    public var sensorLifeDays: Int

    public var latestReading: G6StoredReading?

    public var recentReadings: [G6StoredReading]

    /// Firmware version string from the transmitter version response.
    public var firmwareVersion: String?

    public var isOnboarded: Bool

    /// Resume point for an interrupted setup; nil once onboarding finishes.
    public var setupStep: G6SetupStep?

    /// The transmitter's own algorithm state from the most recent reading.
    /// A session can be running while the time message still reports no
    /// session start — during warm-up, notably — so session presence is
    /// taken from here rather than from the start date alone.
    public var algorithmStateRawValue: UInt8?

    /// When the transmitter last reported its algorithm state, usable reading or not.
    public var algorithmStateDate: Date?

    /// Why the last attempt to start a sensor failed, if it did. Kept so the
    /// UI can explain a refusal instead of showing "No Sensor" as though
    /// nothing had been tried.
    public var lastSessionStartFailure: String?

    /// Commands waiting for the next connection. Persisted because the
    /// transmitter may be minutes away and the user's entered sensor code or
    /// calibration must not vanish if the app is relaunched meanwhile.
    public var pendingCommands: [Command.RawValue]

    /// Flagged commands that failed to send or expired unsent, oldest
    /// first, at most one per kind (stop, start, calibration). Never re-sent;
    /// kept so the user is told and can act on each. One slot for all of
    /// them let a failed stop overwrite a failed calibration from the same
    /// connection, and the user never heard about the calibration.
    public var undeliveredCommands: [UndeliveredCommand]

    /// Built from another controller's shared configuration, as on a watch:
    /// it reads the transmitter on its own slot and never sends commands.
    public var configuredByAnotherController = false

    /// The Read on Apple Watch setting: the host passes this transmitter to
    /// its watch only while it is on.
    public var watchDirectReadEnabled = false

    /// Whether the calibration advice was read through to the entry page.
    public var calibrationAdviceSeen = false

    // MARK: - Battery

    /// Last battery read of the current transmitter; nil until read or after
    /// the transmitter is replaced.
    public var battery: G6BatteryStatus?

    public var isBatteryLow: Bool {
        return battery?.isLow ?? false
    }

    public var isBatteryVeryLow: Bool {
        return battery?.isVeryLow ?? false
    }

    /// Headline battery level for the settings row.
    public enum BatteryLevel {
        case unknown, normal, low, veryLow
    }

    public var batteryLevel: BatteryLevel {
        guard let battery = battery, battery.hasPlausibleVoltage else {
            return .unknown
        }
        if battery.isVeryLow {
            return .veryLow
        }
        if battery.isLow {
            return .low
        }
        return .normal
    }

    public init(
        transmitterID: String,
        peripheralIdentifier: UUID? = nil,
        transmitterStartDate: Date? = nil,
        sensorStartDate: Date? = nil,
        sensorCode: String? = nil,
        shouldSyncToRemoteService: Bool = true,
        passiveModeEnabled: Bool = false,
        transmitterSlot: TransmitterSlot = .default,
        transmitterExpiryInDays: UInt16? = nil,
        sensorLifeDays: Int = TransmitterManagerState.defaultSensorLifeDays,
        latestReading: G6StoredReading? = nil,
        recentReadings: [G6StoredReading] = [],
        firmwareVersion: String? = nil,
        isOnboarded: Bool = false,
        setupStep: G6SetupStep? = nil,
        pendingCommands: [Command.RawValue] = [],
        lastSessionStartFailure: String? = nil,
        undeliveredCommands: [UndeliveredCommand] = [],
        algorithmStateRawValue: UInt8? = nil,
        algorithmStateDate: Date? = nil,
        battery: G6BatteryStatus? = nil
    ) {
        self.transmitterID = transmitterID
        self.peripheralIdentifier = peripheralIdentifier
        self.transmitterStartDate = transmitterStartDate
        self.sensorStartDate = sensorStartDate
        self.sensorCode = sensorCode
        self.shouldSyncToRemoteService = shouldSyncToRemoteService
        self.passiveModeEnabled = passiveModeEnabled
        self.transmitterSlot = transmitterSlot
        self.transmitterExpiryInDays = transmitterExpiryInDays
        self.sensorLifeDays = TransmitterManagerState.clampedSensorLifeDays(sensorLifeDays)
        self.latestReading = latestReading
        self.recentReadings = recentReadings
        self.firmwareVersion = firmwareVersion
        self.isOnboarded = isOnboarded
        self.setupStep = setupStep
        self.pendingCommands = pendingCommands
        self.lastSessionStartFailure = lastSessionStartFailure
        self.undeliveredCommands = undeliveredCommands
        self.algorithmStateRawValue = algorithmStateRawValue
        self.algorithmStateDate = algorithmStateDate
        self.battery = battery
    }

    public init?(rawValue: RawValue) {
        guard let transmitterID = rawValue["transmitterID"] as? String else {
            return nil
        }

        // Migration from CGMBLEKit: G6SensorKit always writes
        // `passiveModeEnabled`, and CGMBLEKit never does (Trio's fork does
        // write `sensorLifeDays`). CGMBLEKit ran passive-only, so its state
        // migrates into passive mode with onboarding already complete.
        let isLegacyCGMBLEKitState = rawValue["passiveModeEnabled"] == nil

        // UInt16 cannot round-trip through a property list, so accept Int too.
        let expiry = (rawValue["transmitterExpiryInDays"] as? UInt16)
            ?? (rawValue["transmitterExpiryInDays"] as? Int).map { UInt16(clamping: $0) }

        let transmitterStartDate = rawValue["transmitterStartDate"] as? Date

        // CGMBLEKit stores the session start as an offset from transmitter
        // activation; G6SensorKit stores the date itself.
        var sensorStartDate = rawValue["sensorStartDate"] as? Date
        if sensorStartDate == nil, let transmitterStartDate = transmitterStartDate {
            let offset = (rawValue["sensorStartOffset"] as? UInt32)
                ?? (rawValue["sensorStartOffset"] as? Int).map { UInt32(clamping: $0) }
            // UInt32.max is CGMBLEKit's "no session"; a start in the future is no session either.
            if let offset = offset, offset != .max {
                let start = transmitterStartDate.addingTimeInterval(TimeInterval(offset))
                sensorStartDate = start <= Date() ? start : nil
            }
        }

        self.init(
            transmitterID: transmitterID,
            peripheralIdentifier: (rawValue["peripheralIdentifier"] as? String).flatMap(UUID.init(uuidString:)),
            transmitterStartDate: transmitterStartDate,
            sensorStartDate: sensorStartDate,
            sensorCode: rawValue["sensorCode"] as? String,
            shouldSyncToRemoteService: rawValue["shouldSyncToRemoteService"] as? Bool ?? true,
            passiveModeEnabled: rawValue["passiveModeEnabled"] as? Bool ?? isLegacyCGMBLEKitState,
            transmitterSlot: (rawValue["transmitterSlot"] as? Int).flatMap { UInt8(exactly: $0) }.flatMap(TransmitterSlot.init(rawValue:)) ?? .default,
            transmitterExpiryInDays: expiry,
            sensorLifeDays: rawValue["sensorLifeDays"] as? Int ?? TransmitterManagerState.defaultSensorLifeDays,
            latestReading: (rawValue["latestReading"] as? G6StoredReading.RawValue).flatMap(G6StoredReading.init(rawValue:)),
            recentReadings: (rawValue["recentReadings"] as? [G6StoredReading.RawValue])?.compactMap(G6StoredReading.init(rawValue:)) ?? [],
            firmwareVersion: rawValue["firmwareVersion"] as? String,
            isOnboarded: rawValue["isOnboarded"] as? Bool ?? isLegacyCGMBLEKitState,
            setupStep: (rawValue["setupStep"] as? String).flatMap(G6SetupStep.init(rawValue:)),
            pendingCommands: rawValue["pendingCommands"] as? [Command.RawValue] ?? [],
            lastSessionStartFailure: rawValue["lastSessionStartFailure"] as? String,
            // "undeliveredCommand" is the single record older builds kept.
            undeliveredCommands: (rawValue["undeliveredCommands"] as? [[String: Any]])?.compactMap(UndeliveredCommand.init(rawValue:))
                ?? (rawValue["undeliveredCommand"] as? [String: Any]).flatMap(UndeliveredCommand.init(rawValue:)).map { [$0] }
                ?? [],
            algorithmStateRawValue: (rawValue["algorithmState"] as? Int).map { UInt8(clamping: $0) },
            algorithmStateDate: rawValue["algorithmStateDate"] as? Date,
            battery: (rawValue["battery"] as? G6BatteryStatus.RawValue)
                .flatMap(G6BatteryStatus.init(rawValue:))
                .flatMap { $0.hasPlausibleVoltage ? $0 : nil }
        )

        configuredByAnotherController = rawValue["configuredByAnotherController"] as? Bool ?? false
        watchDirectReadEnabled = rawValue["watchDirectReadEnabled"] as? Bool ?? false
        calibrationAdviceSeen = rawValue["calibrationAdviceSeen"] as? Bool ?? false
    }

    public var rawValue: RawValue {
        var raw: RawValue = [
            "transmitterID": transmitterID,
            "shouldSyncToRemoteService": shouldSyncToRemoteService,
            "sensorLifeDays": sensorLifeDays,
            // Written unconditionally: its absence is the migration signal
            // for CGMBLEKit-shaped states (see init?(rawValue:)).
            "passiveModeEnabled": passiveModeEnabled,
        ]

        raw["peripheralIdentifier"] = peripheralIdentifier?.uuidString
        raw["transmitterStartDate"] = transmitterStartDate
        raw["sensorStartDate"] = sensorStartDate
        raw["sensorCode"] = sensorCode
        raw["transmitterExpiryInDays"] = transmitterExpiryInDays.map { Int($0) }
        raw["latestReading"] = latestReading?.rawValue
        raw["firmwareVersion"] = firmwareVersion

        if !recentReadings.isEmpty {
            raw["recentReadings"] = recentReadings.suffix(Self.recentReadingsPersistenceCap).map { $0.rawValue }
        }

        // Sparse writes: only persist flags when set.
        if isOnboarded {
            raw["isOnboarded"] = true
        }
        if transmitterSlot != .default {
            raw["transmitterSlot"] = Int(transmitterSlot.rawValue)
        }
        if configuredByAnotherController {
            raw["configuredByAnotherController"] = true
        }
        if watchDirectReadEnabled {
            raw["watchDirectReadEnabled"] = true
        }
        if calibrationAdviceSeen {
            raw["calibrationAdviceSeen"] = true
        }
        raw["setupStep"] = setupStep?.rawValue
        if !pendingCommands.isEmpty {
            raw["pendingCommands"] = pendingCommands
        }
        raw["lastSessionStartFailure"] = lastSessionStartFailure
        if !undeliveredCommands.isEmpty {
            raw["undeliveredCommands"] = undeliveredCommands.map(\.rawValue)
        }
        raw["algorithmState"] = algorithmStateRawValue.map { Int($0) }
        raw["algorithmStateDate"] = algorithmStateDate

        raw["battery"] = battery?.rawValue

        return raw
    }

    // MARK: - Derived lifecycle values

    /// `true` once the transmitter reports the 180-day Anubis lifetime, the
    /// only known signal; anything else counts as stock.
    public var isAnubis: Bool {
        return transmitterExpiryInDays == 180
    }

    /// The slot direct mode authenticates on: the chosen one if this
    /// transmitter accepts it, otherwise the default.
    public var effectiveTransmitterSlot: TransmitterSlot {
        return transmitterSlot.resolved(isAnubis: isAnubis)
    }

    /// The slot a watch reading alongside this phone takes. In passive mode
    /// the Dexcom app holds the phone app slot.
    public var secondaryTransmitterSlot: TransmitterSlot {
        return TransmitterSlot.secondary(alongside: passiveModeEnabled ? .phoneApp : effectiveTransmitterSlot, isAnubis: isAnubis)
    }

    /// What a watch needs to read this transmitter itself: its ID, lifetime
    /// and the slot to use. Activation and session start come from the
    /// transmitter, and are left out so that re-reading them, which can shift
    /// them by a second, does not change the export. The link, readings and
    /// commands stay with this controller.
    var sharedState: RawValue {
        var shared = G6CGMManagerState(
            transmitterID: transmitterID,
            transmitterSlot: secondaryTransmitterSlot,
            transmitterExpiryInDays: transmitterExpiryInDays,
            sensorLifeDays: sensorLifeDays,
            isOnboarded: true
        )
        shared.configuredByAnotherController = true
        return shared.rawValue
    }

    /// Another controller's shared state as a manager of its own, reading
    /// directly on the slot that controller picked for it.
    static func adopted(from shared: RawValue) -> G6CGMManagerState? {
        guard let passed = G6CGMManagerState(rawValue: shared), passed.configuredByAnotherController else {
            return nil
        }
        var state = G6CGMManagerState(
            transmitterID: passed.transmitterID,
            transmitterSlot: passed.transmitterSlot,
            transmitterExpiryInDays: passed.transmitterExpiryInDays,
            sensorLifeDays: passed.sensorLifeDays,
            isOnboarded: true
        )
        state.configuredByAnotherController = true
        return state
    }

    public var warmupPeriod: TimeInterval {
        return isAnubis ? Self.anubisWarmupPeriod : Self.stockWarmupPeriod
    }

    /// The transmitter reports its own lifetime in the version response, and
    /// that is authoritative — a field unit reported 110 days, which matches
    /// neither the stock assumption of 100 nor the Anubis 180. The constants
    /// are only a fallback for before the first version read.
    public var transmitterLifetime: TimeInterval {
        if let days = transmitterExpiryInDays, days > 0 {
            return .hours(24 * Double(days))
        }
        return isAnubis ? Self.anubisTransmitterLifetime : Self.stockTransmitterLifetime
    }

    /// The transmitter is running a session, whether or not it has told us
    /// when it started. Anything other than stopped counts.
    public var hasActiveSession: Bool {
        if sensorStartDate != nil {
            return true
        }
        guard let raw = algorithmStateRawValue else {
            return false
        }
        let state = CalibrationState(rawValue: raw)
        return !state.isStopped && raw != 0
    }

    /// A session is running but the transmitter has not reported a start
    /// time, so elapsed and remaining time cannot be shown.
    public var hasSessionWithUnknownStart: Bool {
        return hasActiveSession && sensorStartDate == nil
    }

    /// The transmitter's latest reading says the sensor has failed. Failed
    /// readings carry no usable glucose, so `latestReading` never shows it.
    public var isSensorFailed: Bool {
        return algorithmStateRawValue.map { CalibrationState(rawValue: $0).isSensorFailed } ?? false
    }

    public var sensorCondition: SensorCondition? {
        return SensorCondition.current(
            state: algorithmStateRawValue.map(CalibrationState.init(rawValue:)),
            stateDate: algorithmStateDate,
            latestReadingDate: latestReading?.date
        )
    }

    /// Past its reported lifetime. An expired transmitter still authenticates
    /// and answers reads, but refuses to start a new sensor session.
    public var isTransmitterExpired: Bool {
        guard let expiration = transmitterExpirationDate else {
            return false
        }
        return expiration < Date()
    }

    /// Session length: user-configured for Anubis, otherwise the stock 10 days.
    public var sensorLife: TimeInterval {
        return .hours(24 * Double(isAnubis ? sensorLifeDays : TransmitterManagerState.defaultSensorLifeDays))
    }

    public var sensorExpirationDate: Date? {
        return sensorStartDate?.addingTimeInterval(sensorLife)
    }

    /// Unknown until the first version read: the fallback constants in
    /// `transmitterLifetime` are guesses (a 180-day Anubis would alert as
    /// "expired" against the stock 90 days), so no expiry is reported before
    /// the transmitter's own value is in.
    public var transmitterExpirationDate: Date? {
        guard transmitterExpiryInDays != nil else {
            return nil
        }
        return transmitterStartDate?.addingTimeInterval(transmitterLifetime)
    }

    public var isInWarmup: Bool {
        guard let sensorStartDate = sensorStartDate,
              Date().timeIntervalSince(sensorStartDate) < warmupPeriod
        else {
            return false
        }
        // The warm-up length is a guess where the transmitter's own state is
        // known: an Anubis transmitter warms up in 50 minutes, and passive
        // mode never reads the version that tells it is one. A state seen in
        // this session that is past warm-up (OK, or any other) decides.
        if let raw = algorithmStateRawValue, let seen = algorithmStateDate, seen >= sensorStartDate,
           !CalibrationState(rawValue: raw).isInWarmup {
            return false
        }
        return true
    }

    public var warmupEndDate: Date? {
        return sensorStartDate?.addingTimeInterval(warmupPeriod)
    }

    /// A session start is queued but the transmitter has not acknowledged it
    /// yet, so there is no start date to judge warm-up by — it is about to
    /// begin rather than already running.
    public var hasPendingSessionStart: Bool {
        return pendingCommands.contains { raw in
            if case .startSensor? = Command(rawValue: raw) {
                return true
            }
            return false
        }
    }

    /// The undelivered commands that still describe something wrong. A
    /// stop matters until the session ends some other way, a start until
    /// one is running. A calibration has no such condition to watch, so it
    /// is shown until the user has acknowledged the alert.
    public var outstandingUndeliveredCommands: [UndeliveredCommand] {
        undeliveredCommands.filter { undelivered in
            switch undelivered.entry.command {
            case .stopSensor:
                return sensorStartDate != nil
            case .startSensor:
                return !hasActiveSession
            case .calibrateSensor, .resetTransmitter:
                return !undelivered.acknowledged
            }
        }
    }

    /// Records a flagged command that will not reach the transmitter,
    /// replacing an earlier record of the same kind.
    mutating func recordUndelivered(_ undelivered: UndeliveredCommand) {
        undeliveredCommands.removeAll { $0.entry.command.supersededBy(undelivered.entry.command) }
        undeliveredCommands.append(undelivered)
    }

    /// Forgets a failed stop once the session has ended and a failed start
    /// once one is running. Only hiding it was not enough: a stop recorded
    /// as failed came back as "not stopped" on the user's next sensor.
    mutating func clearResolvedUndeliveredCommands() {
        let sessionEnded = sensorStartDate == nil
        let sessionRunning = hasActiveSession
        undeliveredCommands.removeAll { undelivered in
            switch undelivered.entry.command {
            case .stopSensor:
                return sessionEnded
            case .startSensor:
                return sessionRunning
            case .calibrateSensor, .resetTransmitter:
                return false
            }
        }
    }

    /// A session stop the user asked for that the transmitter has not
    /// received yet. Until it does, the session keeps running — and with a
    /// failing link that can be a long time.
    public var pendingSessionStop: QueuedCommand? {
        return pendingCommands.lazy
            .compactMap(QueuedCommand.init(rawValue:))
            .first { entry in
                if case .stopSensor = entry.command {
                    return true
                }
                return false
            }
    }

    /// The device model implied by the transmitter ID prefix. G6 transmitters
    /// use `8…`; Dexcom ONE uses `5…` or `C…`.
    public var deviceModel: String {
        switch G6TransmitterModel(transmitterID: transmitterID) {
        case .g6: return "Dexcom G6"
        case .one: return "Dexcom ONE"
        }
    }
}


/// A glucose reading reduced to what needs persisting.
public struct G6StoredReading: RawRepresentable, Equatable {
    public typealias RawValue = [String: Any]

    public let date: Date
    public let glucoseMgDL: Double
    public let trendRateMgDLPerMinute: Double?
    public let isDisplayOnly: Bool
    public let syncIdentifier: String
    public let calibrationStateRawValue: UInt8

    public init(date: Date, glucoseMgDL: Double, trendRateMgDLPerMinute: Double?, isDisplayOnly: Bool, syncIdentifier: String, calibrationStateRawValue: UInt8) {
        self.date = date
        self.glucoseMgDL = glucoseMgDL
        self.trendRateMgDLPerMinute = trendRateMgDLPerMinute
        self.isDisplayOnly = isDisplayOnly
        self.syncIdentifier = syncIdentifier
        self.calibrationStateRawValue = calibrationStateRawValue
    }

    public init?(rawValue: RawValue) {
        guard let date = rawValue["date"] as? Date,
              let glucoseMgDL = rawValue["glucoseMgDL"] as? Double,
              let syncIdentifier = rawValue["syncIdentifier"] as? String
        else {
            return nil
        }

        self.init(
            date: date,
            glucoseMgDL: glucoseMgDL,
            trendRateMgDLPerMinute: rawValue["trendRateMgDLPerMinute"] as? Double,
            isDisplayOnly: rawValue["isDisplayOnly"] as? Bool ?? false,
            syncIdentifier: syncIdentifier,
            calibrationStateRawValue: (rawValue["calibrationState"] as? Int).map { UInt8(clamping: $0) } ?? 0
        )
    }

    public var rawValue: RawValue {
        var raw: RawValue = [
            "date": date,
            "glucoseMgDL": glucoseMgDL,
            "syncIdentifier": syncIdentifier,
            "calibrationState": Int(calibrationStateRawValue),
        ]
        raw["trendRateMgDLPerMinute"] = trendRateMgDLPerMinute
        if isDisplayOnly {
            raw["isDisplayOnly"] = true
        }
        return raw
    }

    public var calibrationState: CalibrationState {
        return CalibrationState(rawValue: calibrationStateRawValue)
    }
}

/// One battery status read from the transmitter.
public struct G6BatteryStatus: RawRepresentable, Equatable {
    public typealias RawValue = [String: Any]

    /// Minimum plausible voltage in millivolts for a live transmitter.
    public static let minimumPlausibleMillivolts = Int(BatteryStatusRxMessage.minimumPlausibleVoltage) * 10

    /// Battery B gives out first.
    public static let lowMillivolts = 2750
    public static let veryLowMillivolts = 2700

    /// Hundredths of a volt (310 is 3.10 V).
    public let voltageA: UInt16
    public let voltageB: UInt16
    public let resistance: UInt16
    public let runtimeDays: Int?
    public let temperature: Int?
    public let date: Date

    public init(voltageA: UInt16, voltageB: UInt16, resistance: UInt16, runtimeDays: Int?, temperature: Int?, date: Date) {
        self.voltageA = voltageA
        self.voltageB = voltageB
        self.resistance = resistance
        self.runtimeDays = runtimeDays
        self.temperature = temperature
        self.date = date
    }

    public init(message: BatteryStatusRxMessage, date: Date = Date()) {
        self.init(
            voltageA: message.voltageA,
            voltageB: message.voltageB,
            resistance: message.resist,
            runtimeDays: message.runtime,
            temperature: message.temperature,
            date: date
        )
    }

    public init?(rawValue: RawValue) {
        guard let voltageA = rawValue["voltageA"] as? Int,
              let voltageB = rawValue["voltageB"] as? Int,
              let resistance = rawValue["resistance"] as? Int,
              let date = rawValue["date"] as? Date
        else {
            return nil
        }

        self.init(
            voltageA: UInt16(clamping: voltageA),
            voltageB: UInt16(clamping: voltageB),
            resistance: UInt16(clamping: resistance),
            runtimeDays: rawValue["runtimeDays"] as? Int,
            temperature: rawValue["temperature"] as? Int,
            date: date
        )
    }

    // UInt16 cannot round-trip through a property list, so store Int.
    public var rawValue: RawValue {
        var raw: RawValue = [
            "voltageA": Int(voltageA),
            "voltageB": Int(voltageB),
            "resistance": Int(resistance),
            "date": date,
        ]
        raw["runtimeDays"] = runtimeDays
        raw["temperature"] = temperature
        return raw
    }

    public var voltageAMillivolts: Int {
        return Int(voltageA) * 10
    }

    public var voltageBMillivolts: Int {
        return Int(voltageB) * 10
    }

    public var hasPlausibleVoltage: Bool {
        return voltageAMillivolts >= Self.minimumPlausibleMillivolts
            && voltageBMillivolts >= Self.minimumPlausibleMillivolts
    }

    public var isLow: Bool {
        return hasPlausibleVoltage && voltageBMillivolts <= Self.lowMillivolts
    }

    public var isVeryLow: Bool {
        return hasPlausibleVoltage && voltageBMillivolts <= Self.veryLowMillivolts
    }
}

// [String: Any] is not Equatable, so the conformance is written out. The
// change detection in the manager depends on it: without it every state
// write would notify observers and re-persist.
extension G6CGMManagerState: Equatable {
    public static func == (lhs: G6CGMManagerState, rhs: G6CGMManagerState) -> Bool {
        return lhs.transmitterID == rhs.transmitterID
            && lhs.peripheralIdentifier == rhs.peripheralIdentifier
            && lhs.transmitterStartDate == rhs.transmitterStartDate
            && lhs.sensorStartDate == rhs.sensorStartDate
            && lhs.sensorCode == rhs.sensorCode
            && lhs.shouldSyncToRemoteService == rhs.shouldSyncToRemoteService
            && lhs.passiveModeEnabled == rhs.passiveModeEnabled
            && lhs.transmitterSlot == rhs.transmitterSlot
            && lhs.transmitterExpiryInDays == rhs.transmitterExpiryInDays
            && lhs.sensorLifeDays == rhs.sensorLifeDays
            && lhs.latestReading == rhs.latestReading
            && lhs.recentReadings == rhs.recentReadings
            && lhs.firmwareVersion == rhs.firmwareVersion
            && lhs.isOnboarded == rhs.isOnboarded
            && lhs.setupStep == rhs.setupStep
            && lhs.lastSessionStartFailure == rhs.lastSessionStartFailure
            && lhs.undeliveredCommands == rhs.undeliveredCommands
            && lhs.algorithmStateRawValue == rhs.algorithmStateRawValue
            && lhs.algorithmStateDate == rhs.algorithmStateDate
            && lhs.battery == rhs.battery
            && lhs.configuredByAnotherController == rhs.configuredByAnotherController
            && lhs.watchDirectReadEnabled == rhs.watchDirectReadEnabled
            && lhs.calibrationAdviceSeen == rhs.calibrationAdviceSeen
            && NSArray(array: lhs.pendingCommands) == NSArray(array: rhs.pendingCommands)
    }
}
