//
//  G6Alert.swift
//  G6SensorKit
//
//  Copyright © 2026 Nightscout Foundation. MIT License.
//
//  Sensor lifecycle alerts issued through LoopKit's alert pipeline.
//  Interruption levels follow LibreLoop's reasoning: advance notice is
//  informational, imminent expiry and failures are time-sensitive, and a
//  failed sensor that stops all data is critical.
//
//  NOTE: alert delivery is the host's responsibility. Loop routes these
//  through AlertManager; Trio routes them through TrioAlertManager on the
//  dev branch. Trio's older main branch discarded plugin alerts silently.
//

import Foundation
import LoopKit
import G6SensorCore

enum G6Alert: String, CaseIterable {
    case sensorExpiringSoon
    case sensorExpiringImminently
    case sensorExpired
    case sensorFailed
    case signalLoss
    case calibrationNeeded
    case transmitterExpiringSoon
    case transmitterExpired
    case transmitterBatteryLow
    case transmitterBatteryVeryLow
    case lastSessionForTransmitter
    case commandDelayed
    case commandFailed

    init?(rawValue: Alert.AlertIdentifier) {
        guard let match = Self.allCases.first(where: { $0.rawValue == rawValue }) else {
            return nil
        }
        self = match
    }

    var identifier: Alert.AlertIdentifier {
        return rawValue
    }

    /// Replacement reminders are things to act on in your own time; alerts are
    /// things that have already stopped, or are about to stop, your readings.
    var interruptionLevel: Alert.InterruptionLevel {
        switch self {
        case .sensorExpiringSoon,
             .transmitterExpiringSoon,
             .transmitterBatteryLow,
             .lastSessionForTransmitter:
            return .active
        case .sensorExpiringImminently,
             .sensorExpired,
             .signalLoss,
             .calibrationNeeded,
             .transmitterExpired,
             .transmitterBatteryVeryLow,
             .commandDelayed,
             .commandFailed:
            return .timeSensitive
        case .sensorFailed:
            return .critical
        }
    }

    var title: String {
        switch self {
        case .sensorExpiringSoon:
            return LocalizedString("Sensor expires in 24 hours", comment: "Alert title for sensor expiring in a day")
        case .sensorExpiringImminently:
            return LocalizedString("Sensor expires in 2 hours", comment: "Alert title for sensor expiring soon")
        case .sensorExpired:
            return LocalizedString("Sensor expired", comment: "Alert title for expired sensor")
        case .sensorFailed:
            return LocalizedString("Sensor failed", comment: "Alert title for failed sensor")
        case .signalLoss:
            return LocalizedString("No sensor readings", comment: "Alert title for signal loss")
        case .calibrationNeeded:
            return LocalizedString("Calibration needed", comment: "Alert title for calibration request")
        case .transmitterExpiringSoon:
            return LocalizedString("Transmitter expiring soon", comment: "Alert title for a transmitter nearing end of life")
        case .transmitterExpired:
            return LocalizedString("Transmitter expired", comment: "Alert title for an expired transmitter")
        case .transmitterBatteryLow:
            return LocalizedString("Transmitter battery getting low", comment: "Alert title for a low transmitter battery")
        case .transmitterBatteryVeryLow:
            return LocalizedString("Transmitter battery very low", comment: "Alert title for a very low transmitter battery")
        case .lastSessionForTransmitter:
            return LocalizedString("Last session for this transmitter", comment: "Alert title when a transmitter cannot fit another full session")
        case .commandDelayed:
            return LocalizedString("Transmitter not responding", comment: "Alert title when a queued command has waited several connection cycles")
        case .commandFailed:
            return LocalizedString("Request not sent", comment: "Alert title when a command failed to send or expired unsent")
        }
    }

    var body: String {
        switch self {
        case .sensorExpiringSoon:
            return LocalizedString("Your sensor session ends in about 24 hours. Plan to have a new sensor ready.", comment: "Alert body for sensor expiring in a day")
        case .sensorExpiringImminently:
            return LocalizedString("Your sensor session ends in about 2 hours. Change your sensor soon to avoid a gap in readings.", comment: "Alert body for sensor expiring soon")
        case .sensorExpired:
            return LocalizedString("Your sensor reached the end of its session length. Replace the sensor. Readings can continue until the transmitter ends the session or you stop it.", comment: "Alert body for expired sensor")
        case .sensorFailed:
            return LocalizedString("Your sensor stopped working and does not send readings. Remove it and start a new sensor. Until then, measure your glucose with a fingerstick meter.", comment: "Alert body for failed sensor")
        case .signalLoss:
            return LocalizedString("No readings arrived in the last 20 minutes. Keep your phone near your transmitter. If this continues, measure your glucose with a fingerstick meter.", comment: "Alert body for signal loss")
        case .calibrationNeeded:
            return LocalizedString("Your transmitter is asking for a fingerstick calibration to keep readings accurate.", comment: "Alert body for calibration request")
        case .transmitterExpiringSoon:
            return LocalizedString("Your transmitter reaches the end of its life soon. After that, your current sensor continues to run, but you cannot start a new sensor. Order a new transmitter now.", comment: "Alert body for a transmitter nearing end of life")
        case .transmitterExpired:
            return LocalizedString("Your transmitter is at the end of its life. It cannot start a new sensor session. To get glucose readings in this app, you need a new transmitter.", comment: "Alert body for an expired transmitter")
        case .transmitterBatteryLow:
            return LocalizedString("Your transmitter battery is getting low. It should last until the end of your current sensor. Order a new transmitter now, so that you are ready.", comment: "Alert body for a low transmitter battery")
        case .transmitterBatteryVeryLow:
            return LocalizedString("Your transmitter battery is very low. It may stop sending readings at any time, also during a session. Replace the transmitter as soon as possible. If readings stop, measure your glucose with a fingerstick meter.", comment: "Alert body for a very low transmitter battery")
        case .lastSessionForTransmitter:
            return LocalizedString("Your transmitter does not have enough life left for another full sensor session after this one. Have a replacement transmitter ready before this sensor ends.", comment: "Alert body when a transmitter cannot fit another full session")
        case .commandDelayed:
            return LocalizedString("A request is still in the queue for your transmitter. The app sends it when the transmitter connects. Keep your phone near the transmitter. If the transmitter battery is low, the transmitter may not connect.", comment: "Alert body when a queued command has waited several connection cycles")
        case .commandFailed:
            return LocalizedString("The app could not send a request to your transmitter and will not try again. Open the CGM settings and try again.", comment: "Alert body when a command failed to send")
        }
    }

    /// The body, naming the command when the alert is about one. What the
    /// user needs to do differs: a stop or start leaves the session in the
    /// wrong state, a lost calibration needs a fresh fingerstick. Every
    /// unacknowledged undelivered command is named: acknowledging the alert
    /// covers them all, so one must not hide another.
    func body(delayed: Command?, undelivered: [UndeliveredCommand]) -> String {
        switch self {
        case .commandDelayed:
            switch delayed {
            case .stopSensor?:
                return LocalizedString("Your sensor session is still running. The stop request is still in the queue for your transmitter. The app sends it when the transmitter connects. Keep your phone near the transmitter. If the transmitter battery is low, the transmitter may not connect.", comment: "Alert body when a session stop has waited several connection cycles")
            case .startSensor?:
                return LocalizedString("Your new sensor session is not running yet. The start request is still in the queue for your transmitter. The app sends it when the transmitter connects. Keep your phone near the transmitter. If the transmitter battery is low, the transmitter may not connect.", comment: "Alert body when a session start has waited several connection cycles")
            default:
                return body
            }
        case .commandFailed:
            let bodies = undelivered.compactMap { Self.failedBody(for: $0.entry.command) }
            return bodies.isEmpty ? body : bodies.joined(separator: "\n\n")
        default:
            return body
        }
    }

    private static func failedBody(for command: Command) -> String? {
        switch command {
        case .stopSensor:
            return LocalizedString("Your sensor session did not stop. The app could not send the stop request to your transmitter and will not try again. Open the CGM settings and stop the session again. Keep your phone near the transmitter.", comment: "Alert body when a session stop failed to send")
        case .startSensor:
            return LocalizedString("Your new sensor session did not start. The app could not send the start request to your transmitter and will not try again. Open the CGM settings and start the sensor again. Keep your phone near the transmitter.", comment: "Alert body when a session start failed to send")
        case .calibrateSensor:
            return LocalizedString("The transmitter did not use your calibration. The app could not send it to your transmitter in time and will not try again. If you still want to calibrate, do a new fingerstick test and enter the value.", comment: "Alert body when a calibration failed to send or expired unsent")
        case .resetTransmitter:
            return nil
        }
    }

    func alert(managerIdentifier: String, delayed: Command? = nil, undelivered: [UndeliveredCommand] = []) -> Alert {
        let content = Alert.Content(
            title: title,
            body: body(delayed: delayed, undelivered: undelivered),
            acknowledgeActionButtonLabel: LocalizedString("OK", comment: "Alert acknowledgment button label")
        )

        return Alert(
            identifier: Alert.Identifier(managerIdentifier: managerIdentifier, alertIdentifier: identifier),
            foregroundContent: content,
            backgroundContent: content,
            trigger: .immediate,
            interruptionLevel: interruptionLevel
        )
    }
}
