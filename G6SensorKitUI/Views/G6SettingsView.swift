//
//  G6SettingsView.swift
//  G6SensorKitUI
//
//  Copyright © 2026 Nightscout Foundation. MIT License.
//  Portions Copyright © 2022-2026 LoopKit Authors (G7SensorKit). MIT License.
//
//  Layout follows SyaiKit's status section and G7SensorKit's labelled rows.
//

import SwiftUI
import WatchConnectivity
import HealthKit
import LoopKit
import LoopKitUI
import G6SensorKit
import G6SensorCore

final class G6SettingsViewModel: ObservableObject, G6CGMManagerObserver {

    let cgmManager: G6CGMManager

    let toTransmitterDetails: () -> Void
    let toBatteryDetails: () -> Void
    let toSensorLifeSettings: () -> Void
    let toPlacementGuide: () -> Void
    let didRequestDeletion: () -> Void
    let didFinish: () -> Void

    @Published private(set) var state: G6CGMManagerState

    init(
        cgmManager: G6CGMManager,
        toTransmitterDetails: @escaping () -> Void,
        toBatteryDetails: @escaping () -> Void,
        toSensorLifeSettings: @escaping () -> Void,
        toPlacementGuide: @escaping () -> Void,
        didRequestDeletion: @escaping () -> Void,
        didFinish: @escaping () -> Void
    ) {
        self.cgmManager = cgmManager
        state = cgmManager.state
        self.toTransmitterDetails = toTransmitterDetails
        self.toBatteryDetails = toBatteryDetails
        self.toSensorLifeSettings = toSensorLifeSettings
        self.toPlacementGuide = toPlacementGuide
        self.didRequestDeletion = didRequestDeletion
        self.didFinish = didFinish

        cgmManager.addStateObserver(self)
    }

    func g6CGMManagerDidUpdateState(_ manager: G6CGMManager) {
        DispatchQueue.main.async {
            self.state = manager.state
        }
    }

    // MARK: - Derived presentation

    var phase: G6SessionPhase {
        if state.isSensorFailed {
            return .failed
        }
        // Warm-up reported by the transmitter counts even when no start time
        // has come through yet — the session is real, we just cannot date it.
        if let raw = state.algorithmStateRawValue, CalibrationState(rawValue: raw).isInWarmup {
            return .warmup
        }
        // Only meaningful when nothing is running: an expired transmitter
        // cannot start a sensor, but it can certainly still run one.
        if state.isTransmitterExpired, !state.hasActiveSession {
            return .transmitterExpired
        }
        if cgmManager.isAwaitingFirstReading {
            return .awaitingReading
        }
        guard state.hasActiveSession else {
            return .noSession
        }
        if state.isInWarmup {
            return .warmup
        }
        if let expiration = state.sensorExpirationDate, expiration <= Date() {
            return .expired
        }
        switch cgmManager.sensorCondition {
        case .signalLoss?:
            return .signalLoss
        case .temporaryIssue?:
            return .sensorIssue
        case .failed?, nil:
            break
        }
        if let expiration = state.sensorExpirationDate, expiration.timeIntervalSinceNow <= .hours(24) {
            return .expiringSoon
        }
        return .active
    }

    var hasNoRecentReading: Bool {
        guard let date = state.latestReading?.date else {
            // Before the first reading is due (after setup, a relaunch or a
            // switch from CGMBLEKit) nothing is lost yet.
            return state.sensorStartDate != nil && !state.isInWarmup && !cgmManager.isAwaitingFirstReading
        }
        return Date().timeIntervalSince(date) > .minutes(20)
    }

    /// No more readings to show. An expired session can still send readings,
    /// for example on a modified transmitter with a longer session length.
    var sessionIsOver: Bool {
        phase == .failed || (phase == .expired && hasNoRecentReading)
    }

    /// Warm-up shows warm-up progress; otherwise progress through the session.
    var progressFraction: Double {
        switch phase {
        case .noSession, .transmitterExpired:
            return 0
        case .expired, .failed:
            return 1
        case .warmup, .active, .expiringSoon, .sensorIssue, .signalLoss, .awaitingReading:
            break
        }
        if state.isInWarmup, let start = state.sensorStartDate {
            return min(max(Date().timeIntervalSince(start) / state.warmupPeriod, 0), 1)
        }
        guard let start = state.sensorStartDate, let expiration = state.sensorExpirationDate else {
            return 0
        }
        let total = expiration.timeIntervalSince(start)
        guard total > 0 else { return 0 }
        return min(max(Date().timeIntervalSince(start) / total, 0), 1)
    }

    /// Time left until warm-up ends or the session does; nil when undated.
    var remaining: TimeInterval? {
        switch phase {
        case .warmup:
            return state.warmupEndDate.map { max(0, $0.timeIntervalSinceNow) }
        case .active, .expiringSoon, .sensorIssue, .signalLoss, .awaitingReading:
            guard !state.hasSessionWithUnknownStart else { return nil }
            return state.sensorExpirationDate.map { max(0, $0.timeIntervalSinceNow) }
        case .noSession, .transmitterExpired, .expired, .failed:
            return nil
        }
    }

    /// None during warm-up or after signal loss, so a stale value never shows.
    var displayedReading: G6StoredReading? {
        guard let reading = state.latestReading, !hasNoRecentReading, !state.isInWarmup else {
            return nil
        }
        return reading
    }

    var trend: GlucoseTrend? {
        guard let arrow = G6TrendArrow(dexcomRateMgDLPerMinute: displayedReading?.trendRateMgDLPerMinute) else {
            return nil
        }
        // Both number the arrows 1 (up-up-up) to 7 (down-down-down).
        return GlucoseTrend(rawValue: arrow.rawValue)
    }

    /// A calibration in the queue that the app did not send yet.
    var pendingCalibration: (mgdl: Double, enteredAt: Date)? {
        for raw in state.pendingCommands {
            if case let .calibrateSensor(mgdl, date)? = Command(rawValue: raw) {
                return (mgdl, date)
            }
        }
        return nil
    }

    var canCalibrate: Bool {
        state.sensorStartDate != nil && !state.isInWarmup
    }

    // MARK: - Watch direct read

    /// Offered when the host supports it and a paired watch has the app
    /// installed, or while it is on.
    var showsWatchDirectRead: Bool {
        guard cgmManager.cgmManagerDelegate?.supportsWatchDirectRead(for: cgmManager) == true else {
            return false
        }
        if state.watchDirectReadEnabled {
            return true
        }
        guard WCSession.isSupported() else {
            return false
        }
        let session = WCSession.default
        return session.activationState == .activated && session.isPaired && session.isWatchAppInstalled
    }

    func setWatchDirectReadEnabled(_ enabled: Bool) {
        cgmManager.setWatchDirectReadEnabled(enabled)
    }

    /// Nil until the first battery read, which hides the row.
    var batteryLevelText: String? {
        switch state.batteryLevel {
        case .unknown:
            return nil
        case .normal:
            return LocalizedString("Normal", comment: "Battery level: within normal operating range")
        case .low:
            return LocalizedString("Low", comment: "Battery level: low")
        case .veryLow:
            return LocalizedString("Replace Now", comment: "Battery level: very low, replace transmitter")
        }
    }

    var canStartSensor: Bool {
        state.sensorStartDate == nil
    }

    /// A queued start has not reached the transmitter yet. It only goes out
    /// on the next connection, which can be five minutes away, and without
    /// this the screen looked identical to having done nothing at all.
    var isSessionStartPending: Bool {
        state.pendingCommands.contains { raw in
            guard let command = Command(rawValue: raw) else { return false }
            if case .startSensor = command { return true }
            return false
        }
    }

    /// A stop that has not reached the transmitter. The session keeps
    /// running until it does, so the screen must not look as if the stop
    /// either worked or was ignored — a tester pressed the button three times
    /// because nothing changed.
    var pendingSessionStop: QueuedCommand? {
        state.pendingSessionStop
    }

    /// Stops and calibrations that failed to send or expired unsent, while
    /// they are still worth telling the user about. Starts are left out: a
    /// failed start already shows its own explanation.
    var undeliveredCommandNotices: [(title: String, message: String)] {
        state.outstandingUndeliveredCommands.compactMap { undelivered in
            Self.undeliveredNotice(for: undelivered.entry.command)
        }
    }

    private static func undeliveredNotice(for command: Command) -> (title: String, message: String)? {
        switch command {
        case .stopSensor:
            return (
                LocalizedString("Stop Not Sent", comment: "Title shown when a session stop failed to send"),
                LocalizedString("The app could not send the stop to the transmitter. The session continues. Keep your phone near the transmitter and stop the session again.", comment: "Shown when a session stop failed to send")
            )
        case .calibrateSensor:
            return (
                LocalizedString("Calibration Not Sent", comment: "Title shown when a calibration failed to send"),
                LocalizedString("The app could not send your last calibration to the transmitter. The transmitter did not use it. To calibrate, do a new fingerstick test and enter the value.", comment: "Shown when a calibration failed to send or expired unsent")
            )
        case .startSensor, .resetTransmitter:
            return nil
        }
    }

    func stopSensor() {
        // Flagged: if the stop never lands, the user believes the session
        // has ended while it carries on, so they must be told.
        cgmManager.enqueue(.stopSensor(at: Date()), notifyIfUndelivered: true)
    }
}

struct G6SettingsView: View {

    @ObservedObject var viewModel: G6SettingsViewModel

    @EnvironmentObject private var displayGlucosePreference: DisplayGlucosePreference
    @Environment(\.guidanceColors) private var guidanceColors
    @Environment(\.glucoseTintColor) private var glucoseTintColor

    @State private var showingStopConfirmation = false
    @State private var showingDeleteConfirmation = false
    @State private var showingWatchConfirmation = false
    @State private var showingCalibration = false
    @State private var copiedValue: String?

    var body: some View {
        List {
            statusSection
            if !viewModel.state.passiveModeEnabled, !viewModel.canStartSensor {
                calibrationSection
            }
            sensorSection
            transmitterSection
            if viewModel.showsWatchDirectRead {
                watchDirectReadSection
            }
            deleteSection
        }
        .insetGroupedListStyle()
        .navigationBarItems(trailing: Button(LocalizedString("Done", comment: "Settings done button"), action: viewModel.didFinish))
    }

    // MARK: - Status

    private var statusSection: some View {
        Section {
            VStack(spacing: 0) {
                HStack {
                    Spacer()
                    G6TransmitterImage(
                        size: 150,
                        isActive: !viewModel.sessionIsOver && viewModel.phase != .noSession && viewModel.phase != .transmitterExpired,
                        assetName: viewModel.state.isAnubis ? "anubis" : "G6Transmitter"
                    )
                    Spacer()
                }
                sensorLifecycleRow.padding(.bottom, 8)
                lastReadingRow.padding(.top, 8)
            }

            sensorStatusRow
            notices
        }
    }

    @ViewBuilder
    private var sensorLifecycleRow: some View {
        switch viewModel.phase {
        case .noSession, .transmitterExpired:
            HStack {
                Text(LocalizedString("No sensor session.", comment: "Lifecycle row when no session runs"))
                    .foregroundColor(.secondary)
                Spacer()
            }
        case .warmup, .active, .expiringSoon, .sensorIssue, .signalLoss, .awaitingReading:
            if let remaining = viewModel.remaining {
                HStack(alignment: .lastTextBaseline) {
                    Text(viewModel.phase == .warmup
                         ? LocalizedString("Warming up:", comment: "Lifecycle row label during warm-up, followed by the remaining time")
                         : LocalizedString("Sensor expires in:", comment: "Lifecycle row label during the session, followed by the remaining time"))
                        .foregroundColor(.secondary)
                    Spacer()
                    ForEach(Array(Self.remainingComponents(remaining).enumerated()), id: \.offset) { _, component in
                        Text(component.value)
                            .font(.system(size: 28)).fontWeight(.heavy)
                        Text(component.unit)
                            .foregroundColor(.secondary)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Self.durationFormatter.string(from: remaining) ?? "")
            } else {
                HStack {
                    Text(viewModel.phase == .warmup
                         ? LocalizedString("Warming up.", comment: "Lifecycle row during warm-up of unknown length")
                         : viewModel.phase == .awaitingReading
                         ? LocalizedString("Known after the first reading.", comment: "Lifecycle row before the first reading, when the session is not known yet")
                         : LocalizedString("Sensor start time unknown.", comment: "Lifecycle row when the session start is unknown"))
                        .foregroundColor(.secondary)
                    Spacer()
                }
            }
            SwiftUI.ProgressView(value: viewModel.progressFraction)
                .scaleEffect(x: 1, y: 4, anchor: .center).padding(.top, 7)
                .tint(viewModel.phase == .expiringSoon ? guidanceColors.warning : nil)
        case .expired, .failed:
            HStack {
                Text(viewModel.phase == .failed
                     ? LocalizedString("Sensor failed.", comment: "Lifecycle row after a sensor failure")
                     : LocalizedString("Sensor expired.", comment: "Lifecycle row once the session is over"))
                    .foregroundColor(guidanceColors.critical)
                Spacer()
            }
            SwiftUI.ProgressView(value: 1)
                .scaleEffect(x: 1, y: 4, anchor: .center).padding(.top, 7)
                .tint(guidanceColors.critical)
        }
    }

    private static func remainingComponents(_ interval: TimeInterval) -> [(value: String, unit: String)] {
        let totalMinutes = max(0, Int((interval / 60).rounded(.up)))
        let days = totalMinutes / (24 * 60)
        let hours = (totalMinutes % (24 * 60)) / 60
        let minutes = totalMinutes % 60

        if days > 0 {
            return [
                (String(days), LocalizedString("days", comment: "Days unit after a remaining-time number")),
                (String(hours), LocalizedString("hrs", comment: "Hours unit after a remaining-time number"))
            ]
        }
        if hours > 0 {
            return [
                (String(hours), LocalizedString("hrs", comment: "Hours unit after a remaining-time number")),
                (String(minutes), LocalizedString("min", comment: "Minutes unit after a remaining-time number"))
            ]
        }
        return [(String(minutes), LocalizedString("min remaining", comment: "Minutes unit after a remaining-time number, last unit shown"))]
    }

    private static let durationFormatter: DateComponentsFormatter = {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.day, .hour, .minute]
        formatter.unitsStyle = .full
        formatter.maximumUnitCount = 2
        return formatter
    }()

    // MARK: Last reading

    private var lastReadingRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(LocalizedString("Last reading", comment: "Label above the last reading row"))
                .font(.subheadline)
                .foregroundColor(.secondary)
            HStack(alignment: .center) {
                lastReadingValue
                Spacer()
                lastReadingAge
            }
            .accessibilityElement(children: .combine)
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var lastReadingValue: some View {
        if viewModel.sessionIsOver {
            HStack(spacing: 8) {
                badge(systemName: "exclamationmark", color: guidanceColors.critical)
                Text(LocalizedString("Replace Sensor", comment: "Last reading row text once the session is over"))
                    .font(.headline)
                    .lineLimit(2)
            }
        } else if let reading = viewModel.displayedReading {
            HStack(spacing: 8) {
                if let trend = viewModel.trend {
                    Text(trend.symbol)
                        .font(.system(size: 14, weight: .bold))
                        .frame(width: 28, height: 28)
                        .accessibilityLabel(trend.localizedDescription)
                }
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(displayGlucosePreference.format(
                        LoopQuantity(unit: .milligramsPerDeciliter, doubleValue: reading.glucoseMgDL),
                        includeUnit: false))
                        .font(.system(size: 28, weight: .bold))
                    Text(displayGlucosePreference.unit.localizedShortUnitString)
                        .foregroundColor(.secondary)
                }
            }
        } else if viewModel.phase == .warmup {
            HStack(spacing: 8) {
                outlinedBadge(systemName: "clock", color: glucoseTintColor)
                Text(LocalizedString("Sensor Warmup", comment: "Last reading row text during warmup"))
                    .font(.headline)
                    .lineLimit(2)
            }
        } else {
            Text(LocalizedString("– – –", comment: "No glucose value representation (3 dashes for mg/dL)"))
                .font(.system(size: 28, weight: .bold))
                .foregroundColor(.secondary)
        }
    }

    /// Countdown to the next reading while one is due, then minutes since the last.
    /// Hidden in warmup, because the last reading can come from the previous sensor.
    @ViewBuilder
    private var lastReadingAge: some View {
        if let latest = viewModel.state.latestReading?.date, !viewModel.sessionIsOver, viewModel.phase != .warmup {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let age = max(0, context.date.timeIntervalSince(latest))
                if age < Self.readingInterval + Self.readingGrace {
                    let remaining = max(0, Int((Self.readingInterval - age).rounded(.up)))
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .accessibilityHidden(true)
                        Text(String(format: "%d:%02d", remaining / 60, remaining % 60))
                            .monospacedDigit()
                            .accessibilityLabel(String(format: LocalizedString("Next reading in %1$@", comment: "Accessibility label for the countdown to the next reading (1: duration)"),
                                                       Self.countdownFormatter.string(from: TimeInterval(remaining)) ?? ""))
                    }
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                } else {
                    let minutes = Int(age / 60)
                    let color: Color = minutes > 20 ? guidanceColors.critical : (minutes > 10 ? guidanceColors.warning : glucoseTintColor)
                    HStack(spacing: 8) {
                        badge(systemName: "arrow.triangle.2.circlepath", color: color)
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text(minutes < 90 ? String(minutes) : String(minutes / 60))
                                .font(.system(size: 28, weight: .bold))
                            Text(minutes < 90
                                ? LocalizedString("min", comment: "Unit after the minutes-since-last-reading number")
                                : LocalizedString("hr", comment: "Unit after the hours-since-last-reading number"))
                                .foregroundColor(.secondary)
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(Self.durationFormatter.string(from: TimeInterval(minutes * 60)) ?? "")
                    }
                }
            }
        }
    }

    private static let countdownFormatter: DateComponentsFormatter = {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.minute, .second]
        formatter.unitsStyle = .full
        return formatter
    }()

    private static let readingInterval: TimeInterval = 5 * 60
    /// How long past due the countdown holds at 0:00 before the age shows.
    private static let readingGrace: TimeInterval = 60

    private func badge(systemName: String, color: Color) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 14, weight: .bold))
            .foregroundColor(.white)
            .frame(width: 28, height: 28)
            .background(Circle().fill(color))
            .accessibilityHidden(true)
    }

    /// Hollow variant, for states that are pending rather than alarming.
    private func outlinedBadge(systemName: String, color: Color) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 14, weight: .bold))
            .foregroundColor(color)
            .frame(width: 28, height: 28)
            .overlay(Circle().stroke(color, lineWidth: 2))
            .accessibilityHidden(true)
    }

    private struct Status {
        let icon: String
        let color: Color
        let title: String
        let message: String
    }

    private var status: Status {
        switch viewModel.phase {
        case .noSession:
            return Status(
                icon: "plus.circle",
                color: .secondary,
                title: LocalizedString("No Sensor", comment: "Status title when no session runs"),
                message: viewModel.state.passiveModeEnabled
                    ? LocalizedString("Start a sensor in the Dexcom app to get glucose readings.", comment: "Status message without a session in passive mode")
                    : LocalizedString("Start a new sensor to get glucose readings.", comment: "Status message without a session")
            )
        case .awaitingReading:
            return Status(
                icon: "antenna.radiowaves.left.and.right",
                color: .secondary,
                title: LocalizedString("Waiting for Reading", comment: "Status highlight before the first reading arrives, after setup, a relaunch or a switch from CGMBLEKit"),
                message: viewModel.state.passiveModeEnabled
                    ? LocalizedString("Readings show here once the app connected to the transmitter receives its next one, within 5 minutes.", comment: "Status message before the first reading in passive mode")
                    : LocalizedString("The first reading arrives within 5 minutes.", comment: "Status message before the first reading")
            )
        case .warmup:
            return Status(
                icon: "hourglass",
                color: .secondary,
                title: LocalizedString("Warming Up", comment: "Status title during warm-up"),
                message: String(format: LocalizedString("Your sensor is warming up. During the %@ warmup, you get no alerts, alarms or glucose readings.", comment: "Status message during warmup (1: warmup duration, e.g. 2-hour)"), warmupDurationText)
            )
        case .active:
            return Status(
                icon: "checkmark.circle.fill",
                color: .green,
                title: LocalizedString("Sensor OK", comment: "Status title during a normal session"),
                message: LocalizedString("Your sensor works normally.", comment: "Status message during a normal session")
            )
        case .expiringSoon:
            return Status(
                icon: "clock.badge.exclamationmark",
                color: guidanceColors.warning,
                title: LocalizedString("Sensor Ending Soon", comment: "Status title in the last 24 hours of a session"),
                message: LocalizedString("Your sensor session ends in less than 24 hours. Prepare a new sensor.", comment: "Status message in the last 24 hours of a session")
            )
        case .sensorIssue:
            return Status(
                icon: "exclamationmark.circle.fill",
                color: guidanceColors.warning,
                title: LocalizedString("Temporary Sensor Issue", comment: "Status title when the transmitter reports a temporary sensor issue"),
                message: LocalizedString("Your sensor has a temporary issue and does not send readings. Until readings come back, measure your glucose with a fingerstick meter.", comment: "Status message when the transmitter reports a temporary sensor issue")
            )
        case .signalLoss:
            return Status(
                icon: "antenna.radiowaves.left.and.right.slash",
                color: guidanceColors.warning,
                title: LocalizedString("Signal Lost", comment: "Status title after signal loss"),
                message: LocalizedString("No readings for more than 20 minutes. Keep your phone near the transmitter.", comment: "Status message after signal loss")
            )
        case .expired:
            return Status(
                icon: "exclamationmark.triangle.fill",
                color: guidanceColors.critical,
                title: LocalizedString("Sensor Expired", comment: "Status title once the session is over"),
                message: viewModel.hasNoRecentReading
                    ? LocalizedString("Replace your sensor now. You get no glucose readings until you replace it.", comment: "Status message once the session is over")
                    : LocalizedString("Your sensor reached the end of its session length. The transmitter still sends readings, and this app still uses them. Replace the sensor soon. To end the session, use Stop Sensor Session.", comment: "Status message when the session length passed but readings still arrive")
            )
        case .failed:
            return Status(
                icon: "exclamationmark.triangle.fill",
                color: guidanceColors.critical,
                title: LocalizedString("Sensor Failed", comment: "Status title after a sensor failure"),
                message: LocalizedString("Your sensor stopped working. Remove it and replace it now. You get no glucose readings until you replace it.", comment: "Status message after a sensor failure")
            )
        case .transmitterExpired:
            return Status(
                icon: "exclamationmark.triangle.fill",
                color: guidanceColors.critical,
                title: LocalizedString("Transmitter Expired", comment: "Status title when the transmitter is past its life"),
                message: LocalizedString("This transmitter is at the end of its life. It cannot start a new sensor. To pair a new transmitter, go to Transmitter Details.", comment: "Status message when the transmitter is past its life")
            )
        }
    }

    private var sensorStatusRow: some View {
        let status = self.status
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: status.icon)
                .foregroundStyle(status.color)
            VStack(alignment: .leading, spacing: 2) {
                Text(status.title).fontWeight(.heavy).foregroundStyle(.primary)
                Text(status.message).foregroundStyle(.secondary)
            }
        }
    }

    /// "2-hour" or "50-minute", for the warm-up message.
    private var warmupDurationText: String {
        let minutes = Int((viewModel.state.warmupPeriod / 60).rounded())
        if minutes % 60 == 0 {
            return String(format: LocalizedString("%d-hour", comment: "Warmup duration in hours, adjectival (1: hours)"), minutes / 60)
        }
        return String(format: LocalizedString("%d-minute", comment: "Warmup duration in minutes, adjectival (1: minutes)"), minutes)
    }

    // MARK: Notices

    @ViewBuilder
    private var notices: some View {
        if viewModel.isSessionStartPending {
            pending(LocalizedString("The sensor start is in the queue. The app sends it when the transmitter connects again. This can take up to 5 minutes.", comment: "Shown while a session start is waiting for the next connection"))
        }

        if let stop = viewModel.pendingSessionStop {
            // Nothing in state changes when the stop becomes delayed, least of
            // all with no connection, so redraw just past that moment.
            TimelineView(.explicit([stop.queuedAt.addingTimeInterval(CommandQueue.delayedInterval + 1)])) { context in
                if stop.isDelayed(now: context.date) {
                    warning(
                        title: LocalizedString("Stop Not Sent Yet", comment: "Title shown while a session stop has waited several connection cycles"),
                        message: LocalizedString("The stop is still in the queue, so the session continues. The app sends the stop when the transmitter connects. Keep your phone near the transmitter. If the transmitter battery is low, the transmitter may not connect.", comment: "Shown while a session stop has waited several connection cycles"),
                        color: guidanceColors.warning
                    )
                } else {
                    pending(LocalizedString("The session stop is in the queue. The app sends it when the transmitter connects again. This can take up to 5 minutes. Readings continue until then.", comment: "Shown while a session stop is waiting for the next connection"))
                }
            }
        }

        ForEach(Array(viewModel.undeliveredCommandNotices.enumerated()), id: \.offset) { _, notice in
            warning(title: notice.title, message: notice.message, color: guidanceColors.warning)
        }

        // A stored failure outlives the situation that produced it, so only
        // show it while nothing is running.
        if !viewModel.state.hasActiveSession, let failure = viewModel.state.lastSessionStartFailure {
            warning(
                title: LocalizedString("Sensor Could Not Start", comment: "Title shown when the last session start failed"),
                message: failure,
                color: guidanceColors.warning
            )
        }

        // Last, so the session's own status reads first and the battery
        // explains it underneath. Only a new transmitter fixes it.
        if viewModel.state.isBatteryVeryLow {
            warning(
                title: LocalizedString("Transmitter Battery Very Low", comment: "Settings warning title when the transmitter battery is very low"),
                message: LocalizedString("Readings may be missing or late. The transmitter may respond slowly or not at all. This includes when you stop a session or calibrate. Replace the transmitter as soon as possible. If readings stop, measure your glucose with a fingerstick meter.", comment: "Settings banner body when the transmitter battery is very low"),
                color: guidanceColors.critical
            )
        }
    }

    private func warning(title: String, message: String, color: Color) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(color)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).fontWeight(.heavy).foregroundStyle(.primary)
                Text(message).foregroundStyle(.secondary)
            }
            Spacer()
        }
    }

    private func pending(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            SwiftUI.ProgressView()
            Text(message)
                .foregroundStyle(.secondary)
            Spacer()
        }
    }

    // MARK: - Sensor

    /// Weekday, date and time; `j` follows the user's 12/24-hour setting.
    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("EEEMMMdjmm")
        return formatter
    }()

    private var sensorSection: some View {
        Section(header: Text(LocalizedString("Sensor", comment: "Settings section: sensor"))) {
            if viewModel.state.hasActiveSession || viewModel.state.sensorStartDate != nil {
                LabeledValueView(
                    label: LocalizedString("Sensor Start", comment: "Row label for the sensor start time"),
                    value: viewModel.state.hasSessionWithUnknownStart
                        ? LocalizedString("Unknown", comment: "Value when the session start time is unknown")
                        : viewModel.state.sensorStartDate.map { Self.timeFormatter.string(from: $0) }
                )
                LabeledValueView(
                    label: LocalizedString("Sensor Expiration", comment: "Row label for the sensor expiration time"),
                    value: viewModel.state.hasSessionWithUnknownStart
                        ? nil
                        : viewModel.state.sensorExpirationDate.map { Self.timeFormatter.string(from: $0) }
                )
                // In passive mode the code is entered in the Dexcom app, so it
                // is not known here.
                if !viewModel.state.passiveModeEnabled {
                    LabeledValueView(
                        label: LocalizedString("Sensor Code", comment: "Row label for the sensor code"),
                        value: viewModel.state.sensorCode
                            ?? LocalizedString("Not used", comment: "Value when a session runs without a sensor code")
                    )
                }
            }

            if viewModel.state.isAnubis, !viewModel.state.passiveModeEnabled {
                navRow(
                    LocalizedString("Session Length", comment: "Row to session length settings"),
                    value: String(format: LocalizedString("%d days", comment: "Session length in days (1: days)"), viewModel.state.sensorLifeDays),
                    action: viewModel.toSensorLifeSettings
                )
            }

            if !viewModel.state.passiveModeEnabled {
                if viewModel.canStartSensor {
                    Button(action: viewModel.toPlacementGuide) {
                        Label(LocalizedString("Pair New Sensor", comment: "Button to begin a new sensor session"), systemImage: "plus.circle.fill")
                            .font(.headline)
                    }
                    .disabled(viewModel.state.isTransmitterExpired)
                } else {
                    stopSessionRow
                }
            } else {
                Text(LocalizedString("In passive mode, you manage sessions and calibrations in the Dexcom app.", comment: "Explanation replacing the session action buttons in passive mode"))
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
        }
    }

    @ViewBuilder
    private var stopSessionRow: some View {
        if viewModel.pendingSessionStop != nil {
            // Already queued; another tap would only replace it.
            HStack {
                Text(LocalizedString("Stopping Sensor Session…", comment: "Disabled row shown while a session stop waits for the transmitter"))
                    .foregroundColor(.secondary)
                Spacer()
                SwiftUI.ProgressView()
            }
        } else {
            Button(action: { showingStopConfirmation = true }) {
                Text(LocalizedString("Stop Sensor Session", comment: "Button to stop the sensor session"))
                    .foregroundColor(guidanceColors.critical)
            }
            .confirmationDialog(
                LocalizedString("Stop this sensor session?", comment: "Confirmation title for stopping a session"),
                isPresented: $showingStopConfirmation,
                titleVisibility: .visible
            ) {
                Button(LocalizedString("Stop Session", comment: "Confirm stop session"), role: .destructive, action: viewModel.stopSensor)
            } message: {
                Text(LocalizedString("You get no readings until you start a new sensor. You cannot restart a stopped session.", comment: "Confirmation message for stopping a session"))
            }
        }
    }

    // MARK: - Transmitter

    private var transmitterSection: some View {
        Section(header: Text(LocalizedString("Transmitter", comment: "Settings section: transmitter"))) {
            copyableRow(
                label: LocalizedString("Transmitter ID", comment: "Row label for the transmitter ID"),
                value: viewModel.state.transmitterID
            )
            if let batteryLevel = viewModel.batteryLevelText {
                navRow(
                    LocalizedString("Battery", comment: "Row to transmitter battery details"),
                    value: batteryLevel,
                    valueColor: viewModel.state.isBatteryVeryLow ? guidanceColors.critical : nil,
                    action: viewModel.toBatteryDetails
                )
            }
            navRow(LocalizedString("Transmitter Details", comment: "Row to transmitter details"), action: viewModel.toTransmitterDetails)
        }
    }

    /// Copies on tap and confirms briefly in place.
    private func copyableRow(label: String, value: String) -> some View {
        Button(action: {
            UIPasteboard.general.string = value
            withAnimation { copiedValue = value }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                withAnimation {
                    if copiedValue == value {
                        copiedValue = nil
                    }
                }
            }
        }) {
            HStack {
                Text(label)
                    .foregroundColor(.primary)
                Spacer()
                if copiedValue == value {
                    Text(LocalizedString("Copied", comment: "Confirmation shown briefly after copying a settings value"))
                        .foregroundColor(.secondary)
                } else {
                    Text(value)
                        .foregroundColor(.secondary)
                    Image(systemName: "doc.on.doc")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }
        }
        .contextMenu {
            Button(action: { UIPasteboard.general.string = value }) {
                Label(LocalizedString("Copy", comment: "Context menu action to copy a settings value"), systemImage: "doc.on.doc")
            }
        }
    }

    // MARK: - Calibration

    private var calibrationSection: some View {
        Section {
            if let pending = viewModel.pendingCalibration {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(LocalizedString("Pending Calibration", comment: "Row label for a calibration the app did not send yet"))
                        Spacer()
                        Text(displayGlucosePreference.format(LoopQuantity(unit: .milligramsPerDeciliter, doubleValue: pending.mgdl)))
                            .foregroundColor(.secondary)
                    }
                    Text(String(format: LocalizedString("Entered at %@. The app sends it when the transmitter connects.", comment: "Pending calibration detail (1: time entered)"), DateFormatter.localizedString(from: pending.enteredAt, dateStyle: .none, timeStyle: .short)))
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }
            Button(action: { showingCalibration = true }) {
                HStack {
                    Text(LocalizedString("Calibrate", comment: "Button to enter a calibration"))
                    if !viewModel.canCalibrate {
                        Spacer()
                        Text(viewModel.state.isInWarmup
                             ? LocalizedString("After warmup", comment: "Why calibration is unavailable during warm-up")
                             : LocalizedString("No sensor", comment: "Why calibration is unavailable without a session"))
                            .foregroundColor(.secondary)
                    }
                }
            }
            .disabled(!viewModel.canCalibrate)
            .sheet(isPresented: $showingCalibration) {
                G6CalibrationFlowView(cgmManager: viewModel.cgmManager)
            }
        } header: {
            Text(LocalizedString("Calibration", comment: "Settings section: calibration"))
        } footer: {
            if viewModel.state.isInWarmup {
                Text(LocalizedString("Calibration is available after warmup. Do not make insulin decisions from early readings. Use a fingerstick meter and follow the instructions of your care team.", comment: "Footer explaining warm-up restrictions"))
            }
        }
    }

    /// A row that pushes a detail screen, drawn like a NavigationLink.
    private func navRow(_ title: String, value: String? = nil, valueColor: Color? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                Spacer()
                if let value = value {
                    Text(value)
                        .foregroundColor(valueColor ?? .secondary)
                }
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        // An explicit .primary would override the system's disabled dimming.
        .buttonStyle(G6RowButtonStyle())
    }

    // MARK: - Apple Watch

    /// The watch reads the transmitter itself, on a slot the phone does not use.
    private var watchDirectReadSection: some View {
        Section {
            Toggle(LocalizedString("Read on Apple Watch", comment: "Toggle for the watch reading the G6 transmitter directly"), isOn: Binding(
                get: { viewModel.state.watchDirectReadEnabled },
                set: { enabled in
                    if enabled {
                        showingWatchConfirmation = true
                    } else {
                        viewModel.setWatchDirectReadEnabled(false)
                    }
                }
            ))
            .confirmationDialog(
                LocalizedString("Read on Apple Watch?", comment: "Confirmation title for the watch reading the G6 transmitter directly"),
                isPresented: $showingWatchConfirmation,
                titleVisibility: .visible
            ) {
                Button(LocalizedString("Turn On", comment: "Confirm the watch reading the G6 transmitter directly")) {
                    viewModel.setWatchDirectReadEnabled(true)
                }
            } message: {
                Text(watchSlotWarning(viewModel.state.secondaryTransmitterSlot))
            }
        } header: {
            Text(LocalizedString("Apple Watch", comment: "Section title for the watch reading the G6 transmitter directly"))
        } footer: {
            Text(LocalizedString("The watch connects to the transmitter on its own Bluetooth channel. It continues to get readings when your phone is out of range. The watch only reads glucose. You start, stop and calibrate sessions on this phone.", comment: "Footer explaining the watch reading the G6 transmitter directly"))
        }
    }

    private func watchSlotWarning(_ slot: TransmitterSlot) -> String {
        switch slot {
        case .receiverOrPump:
            return LocalizedString("The watch will use the channel of a Dexcom receiver or pump. If a receiver or pump gets glucose from this transmitter, that device loses its connection and gets no readings. Turn this on only if no receiver or pump uses this transmitter.", comment: "Warning before the watch takes the receiver or pump Bluetooth slot")
        case .phoneApp:
            return LocalizedString("The watch will use the channel of the Dexcom app. Do not connect the Dexcom app to this transmitter while the watch reads it.", comment: "Warning before the watch takes the phone app Bluetooth slot")
        case .anubisExtra:
            return LocalizedString("The watch will use the extra channel of Anubis transmitters. This channel is still in test. If the watch stops getting readings, turn this off.", comment: "Warning before the watch takes the Anubis extra Bluetooth slot")
        }
    }

    // MARK: - Delete

    private var deleteSection: some View {
        Section {
            Button(action: { showingDeleteConfirmation = true }) {
                Text(LocalizedString("Delete CGM", comment: "Button to delete the CGM manager"))
                    .foregroundColor(guidanceColors.critical)
            }
            .confirmationDialog(
                LocalizedString("Delete this CGM?", comment: "Confirmation title for deleting the CGM"),
                isPresented: $showingDeleteConfirmation,
                titleVisibility: .visible
            ) {
                Button(LocalizedString("Delete CGM", comment: "Confirm CGM deletion"), role: .destructive, action: viewModel.didRequestDeletion)
            } message: {
                Text(LocalizedString("This app stops reading from your transmitter. Your sensor session continues on the transmitter.", comment: "Confirmation message for removing the CGM"))
            }
        }
    }
}
