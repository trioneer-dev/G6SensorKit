//
//  G6DetailViews.swift
//  G6SensorKitUI
//
//  Copyright © 2026 Nightscout Foundation. MIT License.
//
//  Calibration entry, transmitter and battery details, Anubis session-length
//  settings, and optional Dexcom Share upload configuration.
//

import SwiftUI
import HealthKit
import LoopKit
import LoopKitUI
import G6SensorKit
import G6SensorCore

// MARK: - Calibration

/// Keeps the calibration screen's "current reading" live. State updates
/// alone are not enough: they only arrive WITH a reading, so without the
/// tick a disconnected transmitter would leave an old reading looking
/// fresh forever.
final class G6CalibrationViewModel: ObservableObject, G6CGMManagerObserver {
    @Published private(set) var latestReading: G6StoredReading?
    @Published private(set) var algorithmState: CalibrationState?
    @Published private(set) var algorithmStateDate: Date?
    @Published private(set) var now = Date()

    private var tick: Timer?

    init(cgmManager: G6CGMManager) {
        latestReading = cgmManager.state.latestReading
        algorithmState = cgmManager.state.algorithmStateRawValue.map(CalibrationState.init(rawValue:))
        algorithmStateDate = cgmManager.state.algorithmStateDate
        cgmManager.addStateObserver(self)

        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            self?.now = Date()
        }
        RunLoop.main.add(timer, forMode: .common)
        tick = timer
    }

    deinit {
        tick?.invalidate()
    }

    func g6CGMManagerDidUpdateState(_ manager: G6CGMManager) {
        DispatchQueue.main.async {
            self.latestReading = manager.state.latestReading
            self.algorithmState = manager.state.algorithmStateRawValue.map(CalibrationState.init(rawValue:))
            self.algorithmStateDate = manager.state.algorithmStateDate
        }
    }

    /// Readings arrive every 5 minutes; one missed reading closes the gate.
    /// The extra 30 seconds absorb delivery jitter so a slightly late reading
    /// does not flicker the gate.
    static let readingFreshnessInterval: TimeInterval = .minutes(5.5)

    /// Why calibration is or is not currently possible.
    enum Readiness {
        case ready
        /// The transmitter asks for a calibration and has no usable reading
        /// to compare against (initial calibrations, calibration errors).
        case requestedWithoutReading
        case noFreshReading
        case notFlat

        var allowsSending: Bool {
            self == .ready || self == .requestedWithoutReading
        }
    }

    var freshReading: G6StoredReading? {
        freshReading(at: now)
    }

    func freshReading(at date: Date) -> G6StoredReading? {
        guard let reading = latestReading,
              date.timeIntervalSince(reading.date) <= Self.readingFreshnessInterval
        else {
            return nil
        }
        return reading
    }

    var readiness: Readiness {
        readiness(at: now)
    }

    /// A fresh, flat reading is needed to compare the fingerstick against; when
    /// the transmitter asks without giving one, it must have reported recently.
    func readiness(at date: Date) -> Readiness {
        if let state = algorithmState, state.needsCalibration, !state.hasReliableGlucose {
            guard let reported = algorithmStateDate,
                  date.timeIntervalSince(reported) <= Self.readingFreshnessInterval
            else {
                return .noFreshReading
            }
            return .requestedWithoutReading
        }
        guard let reading = freshReading(at: date) else {
            return .noFreshReading
        }
        guard G6TrendArrow(dexcomRateMgDLPerMinute: reading.trendRateMgDLPerMinute) == .flat else {
            return .notFlat
        }
        return .ready
    }
}

struct G6CalibrationView: View {

    let cgmManager: G6CGMManager
    let didSubmit: () -> Void

    @StateObject private var viewModel: G6CalibrationViewModel

    @State private var entry: String = ""
    @State private var validationMessage: String?
    @State private var showingGuide = false
    @State private var showingDeviationWarning = false
    /// The deviation when Send was tapped, so the alert does not change under the user.
    @State private var warnedDeviationMgDL: Double = 0

    @EnvironmentObject private var displayGlucosePreference: DisplayGlucosePreference

    private static let minimumMgDL: Double = 40
    private static let maximumMgDL: Double = 400

    /// Deviation from the current reading at or beyond which the big-change
    /// warning shows (mg/dL).
    private static let largeDeviationWarningMgDL: Double = 40

    init(cgmManager: G6CGMManager, didSubmit: @escaping () -> Void) {
        self.cgmManager = cgmManager
        self.didSubmit = didSubmit
        _viewModel = StateObject(wrappedValue: G6CalibrationViewModel(cgmManager: cgmManager))
    }

    private var unit: LoopUnit {
        return displayGlucosePreference.unit
    }

    private var usesDecimals: Bool {
        return unit != .milligramsPerDeciliter
    }

    private var decimalSeparator: String {
        return Locale.current.decimalSeparator ?? "."
    }

    private func quantity(fromMgDL value: Double) -> LoopQuantity {
        return LoopQuantity(unit: .milligramsPerDeciliter, doubleValue: value)
    }

    private func formatted(mgdl value: Double) -> String {
        return displayGlucosePreference.format(quantity(fromMgDL: value))
    }

    /// Latest sensor reading in mg/dL, if one exists and is fresh enough to
    /// calibrate against.
    private var currentValueMgDL: Double? {
        return viewModel.freshReading?.glucoseMgDL
    }

    private var isCalibrationBlocked: Bool {
        return !viewModel.readiness.allowsSending
    }

    private var enteredMgDL: Double? {
        let normalized = entry.replacingOccurrences(of: decimalSeparator, with: ".")
        return Double(normalized).map {
            LoopQuantity(unit: unit, doubleValue: $0).doubleValue(for: .milligramsPerDeciliter)
        }
    }


    private func sanitize(_ input: String) -> String {
        guard usesDecimals else {
            return String(input.filter(\.isNumber).prefix(3))
        }

        var seenSeparator = false
        var result = ""
        for character in input {
            if character.isNumber {
                result.append(character)
            } else if String(character) == decimalSeparator, !seenSeparator {
                seenSeparator = true
                result.append(character)
            }
        }
        return String(result.prefix(5))
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text(LocalizedString("Enter a fingerstick value", comment: "Calibration screen heading"))
                        .font(.title2.bold())

                    Text(LocalizedString("Use a fresh fingerstick reading from your meter, taken just now. Wash and dry your hands first — a value from unwashed fingers can be badly wrong and will teach the sensor the wrong thing.", comment: "Calibration instructions"))

                    Button {
                        showingGuide = true
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "questionmark.circle.fill")
                            Text(LocalizedString("HOW TO CALIBRATE", comment: "Calibration help button"))
                                .font(.subheadline.weight(.semibold))
                        }
                    }

                    HStack {
                        Text(LocalizedString("Current sensor reading", comment: "Calibration: current reading label"))
                        Spacer()
                        if let current = currentValueMgDL {
                            Text(formatted(mgdl: current))
                                .foregroundColor(.secondary)
                        } else {
                            Text(LocalizedString("—", comment: "Placeholder for missing value"))
                                .foregroundColor(.secondary)
                        }
                    }
                    .font(.subheadline)

                    TextField(unit.localizedShortUnitString, text: $entry)
                        .keyboardType(usesDecimals ? .decimalPad : .numberPad)
                        .font(.title3.monospaced())
                        .padding()
                        .background(Color(.secondarySystemBackground))
                        .cornerRadius(10)
                        .onChange(of: entry) { _, newValue in
                            let sanitized = sanitize(newValue)
                            if sanitized != newValue {
                                entry = sanitized
                            }
                            validationMessage = nil
                        }

                    if let validationMessage = validationMessage {
                        Text(validationMessage)
                            .font(.subheadline)
                            .foregroundColor(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    G6CalloutBox(
                        symbolName: "clock.fill",
                        tint: .blue,
                        title: LocalizedString("It may take a few minutes", comment: "Calibration callout title"),
                        body: LocalizedString("The calibration is sent the next time your transmitter connects, which can be up to 5 minutes away. The transmitter may accept it, ask for a second value, or reject it — this screen's status will tell you which.", comment: "Calibration callout body about delivery timing")
                    )

                    switch viewModel.readiness {
                    case .ready:
                        EmptyView()
                    case .requestedWithoutReading:
                        G6CalloutBox(
                            symbolName: "drop.fill",
                            tint: .blue,
                            title: LocalizedString("Your transmitter is asking for a calibration", comment: "Calibration requested without a sensor reading: title"),
                            body: LocalizedString("There is no sensor reading to compare against yet, so your fingerstick is sent as entered.", comment: "Calibration requested without a sensor reading: explanation")
                        )
                    case .noFreshReading:
                        G6CalloutBox(
                            symbolName: "exclamationmark.triangle.fill",
                            tint: .orange,
                            title: LocalizedString("No recent sensor reading", comment: "Calibration unavailable: title"),
                            body: LocalizedString("Calibrating compares your fingerstick to what the sensor reads right now, so it needs a recent reading. Wait for the next reading, then calibrate.", comment: "Calibration unavailable: explanation")
                        )
                    case .notFlat:
                        G6CalloutBox(
                            symbolName: "exclamationmark.triangle.fill",
                            tint: .orange,
                            title: LocalizedString("Glucose is changing", comment: "Calibration unavailable while trend is not flat: title"),
                            body: LocalizedString("Calibrating compares your fingerstick to the current reading, which only works when your glucose is steady. Wait for a flat trend arrow (→), then calibrate.", comment: "Calibration unavailable while trend is not flat: explanation")
                        )
                    }

                }
                .padding()
            }

            Button(action: submitTapped) {
                Text(LocalizedString("Send Calibration", comment: "Calibration submit button"))
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(G6PrimaryButtonStyle())
            .disabled(entry.isEmpty || isCalibrationBlocked)
            .padding()
        }
        .sheet(isPresented: $showingGuide) {
            G6CalibrationGuideView(onDone: { showingGuide = false })
        }
        .alert(
            Text(LocalizedString("Large calibration change", comment: "Calibration deviation warning title")),
            isPresented: $showingDeviationWarning
        ) {
            Button(role: .cancel, action: {}) {
                Text(LocalizedString("Cancel", comment: "Cancel button"))
            }
            Button(action: submit) {
                Text(LocalizedString("Send Anyway", comment: "Confirm calibration despite large deviation"))
            }
        } message: {
            Text(String(
                format: LocalizedString("This is %1$@ away from the current sensor reading. A change this large can be bad for sensor accuracy; try to limit each calibration to at most %2$@ at a time.", comment: "Calibration deviation warning (1: deviation with unit, 2: recommended maximum with unit)"),
                formatted(mgdl: warnedDeviationMgDL),
                formatted(mgdl: Self.largeDeviationWarningMgDL)
            ))
        }
    }

    /// Range first, then a confirmation for a large jump from the current
    /// reading: big corrections can teach the sensor the wrong thing.
    private func submitTapped() {
        guard viewModel.readiness(at: Date()).allowsSending, let valueMgDL = validatedEntryMgDL() else {
            return
        }
        if let current = viewModel.freshReading(at: Date())?.glucoseMgDL,
           abs(valueMgDL - current) >= Self.largeDeviationWarningMgDL {
            warnedDeviationMgDL = abs(valueMgDL - current)
            showingDeviationWarning = true
            return
        }
        send(valueMgDL)
    }

    /// Send Anyway: the gate is checked again, since the alert may have sat
    /// open while the reading went stale or started moving.
    private func submit() {
        guard viewModel.readiness(at: Date()).allowsSending, let valueMgDL = validatedEntryMgDL() else {
            return
        }
        send(valueMgDL)
    }

    private func validatedEntryMgDL() -> Double? {
        guard let valueMgDL = enteredMgDL else {
            validationMessage = LocalizedString("Enter a number.", comment: "Validation message for non-numeric calibration entry")
            return nil
        }

        guard (Self.minimumMgDL...Self.maximumMgDL).contains(valueMgDL) else {
            validationMessage = String(
                format: LocalizedString("Calibrations must be between %1$@ and %2$@. If your meter reads outside that range, treat it and follow your care team's guidance instead of calibrating.", comment: "Validation message for out-of-range calibration (1: minimum with unit, 2: maximum with unit)"),
                displayGlucosePreference.format(quantity(fromMgDL: Self.minimumMgDL)),
                displayGlucosePreference.format(quantity(fromMgDL: Self.maximumMgDL))
            )
            return nil
        }
        return valueMgDL
    }

    private func send(_ valueMgDL: Double) {
        // Flagged so a calibration that never lands is reported rather than
        // silently lost. It is never retried: it only means anything next to
        // the fingerstick it came from.
        cgmManager.enqueue(.calibrateSensor(toMgDL: valueMgDL, at: Date()), notifyIfUndelivered: true)
        didSubmit()
    }
}

// MARK: - Transmitter details

struct G6TransmitterDetailsView: View {

    let cgmManager: G6CGMManager
    let onPairNewTransmitter: () -> Void

    @State private var showingPairConfirmation = false

    /// Mirrors the persisted mode; writes go through the manager, which
    /// rebuilds the session as the other kind.
    @State private var passiveModeEnabled = false

    @State private var showingDirectModeConfirmation = false

    /// Mirrors the slot in use. A slot that can cut off another device is
    /// confirmed before it is saved.
    @State private var transmitterSlot = TransmitterSlot.default

    @State private var pendingSlot: TransmitterSlot?

    var body: some View {
        List {
            // Top of the transmitter screen, matching where the
            // manufacturer's app puts it.
            Section {
                Button {
                    showingPairConfirmation = true
                } label: {
                    Label(LocalizedString("Pair New Transmitter", comment: "Row to pair a different transmitter"), systemImage: "arrow.triangle.2.circlepath")
                }
                .buttonStyle(G6RowButtonStyle())
                .confirmationDialog(
                    LocalizedString("Pair a new transmitter?", comment: "Confirmation title for pairing a new transmitter"),
                    isPresented: $showingPairConfirmation,
                    titleVisibility: .visible
                ) {
                    Button(LocalizedString("Continue", comment: "Confirm pairing a new transmitter"), action: onPairNewTransmitter)
                } message: {
                    Text(cgmManager.state.sensorStartDate != nil
                         ? LocalizedString("Your current sensor session will end. A session lives on the transmitter, so it cannot move to a new one — you will start a fresh session after pairing, and can reuse the sensor you are wearing. Stop the sensor first if your old transmitter is still attached and you want it stopped cleanly. Your other settings are kept.", comment: "Confirmation message for pairing a new transmitter while a session is running")
                         : LocalizedString("You will enter the new transmitter's ID and can then start a sensor session on it. Your other settings are kept.", comment: "Confirmation message for pairing a new transmitter with no session running"))
                }
            }

            Section {
                // Turning passive off is confirmed before the switch: a direct
                // session connects straight away, and two clients talking to
                // the transmitter from one phone interfere with each other.
                Toggle(LocalizedString("Passive Mode", comment: "Toggle label for passive (listen-only) mode"), isOn: Binding(
                    get: { passiveModeEnabled },
                    set: { newValue in
                        if newValue {
                            setPassiveModeEnabled(true)
                        } else {
                            showingDirectModeConfirmation = true
                        }
                    }
                ))
                .confirmationDialog(
                    LocalizedString("Switch to direct mode?", comment: "Confirmation title for turning passive mode off"),
                    isPresented: $showingDirectModeConfirmation,
                    titleVisibility: .visible
                ) {
                    Button(LocalizedString("Switch to Direct Mode", comment: "Confirm turning passive mode off")) {
                        setPassiveModeEnabled(false)
                    }
                } message: {
                    Text(LocalizedString("Close the Dexcom app and turn off its Bluetooth access, or delete it, before switching. Only one app on this phone can talk to the transmitter; if the Dexcom app is still connected, the two will interfere and readings can be lost.", comment: "Warning shown before turning passive mode off"))
                }

                if !passiveModeEnabled {
                    Picker(LocalizedString("Bluetooth Channel", comment: "Picker label for the transmitter Bluetooth slot"), selection: Binding(
                        get: { transmitterSlot },
                        set: { newValue in
                            if newValue == .default {
                                setTransmitterSlot(newValue)
                            } else {
                                pendingSlot = newValue
                            }
                        }
                    )) {
                        ForEach(TransmitterSlot.available(isAnubis: cgmManager.state.isAnubis), id: \.self) { slot in
                            Text(slotName(slot)).tag(slot)
                        }
                    }
                    .confirmationDialog(
                        pendingSlot.map(slotConfirmationTitle) ?? "",
                        isPresented: Binding(
                            get: { pendingSlot != nil },
                            set: { if !$0 { pendingSlot = nil } }
                        ),
                        titleVisibility: .visible,
                        presenting: pendingSlot
                    ) { slot in
                        Button(LocalizedString("Use This Channel", comment: "Confirm switching the transmitter Bluetooth slot")) {
                            setTransmitterSlot(slot)
                        }
                    } message: { slot in
                        Text(slotWarning(slot))
                    }
                }
            } header: {
                Text(LocalizedString("Connection", comment: "Transmitter details section header for connection mode"))
            } footer: {
                if passiveModeEnabled {
                    Text(LocalizedString("Passive mode listens to the Dexcom G6 or ONE app on this phone, which must be installed and running a sensor session with this transmitter. Start, stop and calibrate from the Dexcom app.", comment: "Footer explaining passive mode"))
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(LocalizedString("Direct mode talks to the transmitter itself, which allows starting, stopping and calibrating sessions here. The Dexcom app must not be connected to this transmitter while direct mode is on.", comment: "Footer explaining direct mode"))
                        Text(slotFooter(transmitterSlot))
                    }
                }
            }

            Section {
                row(
                    LocalizedString("Model", comment: "Transmitter detail label for model"),
                    cgmManager.state.isAnubis ? "Anubis" : cgmManager.state.deviceModel
                )
                row(LocalizedString("Transmitter ID", comment: "Transmitter detail label for ID"), cgmManager.state.transmitterID)
                row(
                    LocalizedString("Firmware", comment: "Transmitter detail label for firmware"),
                    cgmManager.state.firmwareVersion ?? LocalizedString("Unknown", comment: "Placeholder for unknown value")
                )
            }

            Section {
                if let start = cgmManager.state.transmitterStartDate {
                    row(
                        LocalizedString("First used", comment: "Transmitter detail label for activation date"),
                        start.formatted(date: .abbreviated, time: .omitted)
                    )
                }
                if let expiration = cgmManager.state.transmitterExpirationDate {
                    row(
                        LocalizedString("Expected to expire", comment: "Transmitter detail label for expiry"),
                        expiration.formatted(date: .abbreviated, time: .omitted)
                    )
                }
                if let days = cgmManager.state.transmitterExpiryInDays {
                    row(
                        LocalizedString("Reported lifetime", comment: "Transmitter detail label for reported lifetime"),
                        String(format: LocalizedString("%d days", comment: "Number of days (1: day count)"), Int(days))
                    )
                }
            } header: {
                Text(LocalizedString("Lifetime", comment: "Transmitter details section header for lifetime"))
            } footer: {
                if cgmManager.state.isTransmitterExpired {
                    Text(LocalizedString("This transmitter is past the end of its life. It still reports readings for a running session, but cannot start a new sensor.", comment: "Footer shown when the transmitter has expired"))
                } else if cgmManager.state.isAnubis {
                    Text(LocalizedString("This transmitter reports an extended 180-day lifetime, which means it has been modified. Warm-up is shorter and you can choose how long sessions run.", comment: "Footer explaining Anubis detection"))
                }
            }

        }
        .listStyle(.insetGrouped)
        .onAppear {
            passiveModeEnabled = cgmManager.state.passiveModeEnabled
            transmitterSlot = cgmManager.state.effectiveTransmitterSlot
        }
    }

    private func setPassiveModeEnabled(_ enabled: Bool) {
        passiveModeEnabled = enabled
        cgmManager.setPassiveModeEnabled(enabled)
    }

    private func setTransmitterSlot(_ slot: TransmitterSlot) {
        transmitterSlot = slot
        cgmManager.setTransmitterSlot(slot)
    }

    private func slotName(_ slot: TransmitterSlot) -> String {
        switch slot {
        case .phoneApp:
            return LocalizedString("Phone App (Default)", comment: "Bluetooth slot option: the Dexcom phone app slot")
        case .receiverOrPump:
            return LocalizedString("Receiver or Pump", comment: "Bluetooth slot option: the Dexcom receiver or pump slot")
        case .anubisExtra:
            return LocalizedString("Anubis Extra", comment: "Bluetooth slot option: the third slot only Anubis transmitters have")
        }
    }

    private func slotFooter(_ slot: TransmitterSlot) -> String {
        switch slot {
        case .phoneApp:
            return LocalizedString("This app uses the same Bluetooth channel as the Dexcom app. Change it only if another device, such as a watch, needs this channel.", comment: "Footer for the phone app Bluetooth slot")
        case .receiverOrPump:
            return LocalizedString("This app uses the channel normally kept for a Dexcom receiver or a pump, which leaves the phone app channel free for another device.", comment: "Footer for the receiver or pump Bluetooth slot")
        case .anubisExtra:
            return LocalizedString("This app uses the extra channel only Anubis transmitters have, which leaves the other two free for other devices.", comment: "Footer for the Anubis extra Bluetooth slot")
        }
    }

    private func slotConfirmationTitle(_ slot: TransmitterSlot) -> String {
        switch slot {
        case .phoneApp, .receiverOrPump:
            return LocalizedString("Use the receiver or pump channel?", comment: "Confirmation title for switching to the receiver or pump Bluetooth slot")
        case .anubisExtra:
            return LocalizedString("Use the Anubis extra channel?", comment: "Confirmation title for switching to the Anubis extra Bluetooth slot")
        }
    }

    private func slotWarning(_ slot: TransmitterSlot) -> String {
        switch slot {
        case .phoneApp, .receiverOrPump:
            return LocalizedString("A Dexcom receiver, or a pump that gets glucose from this transmitter, uses this channel. If you have one, it will lose its connection and stop getting readings. Choose this only if no receiver or pump uses this transmitter. The change applies the next time this app connects.", comment: "Warning before switching to the receiver or pump Bluetooth slot")
        case .anubisExtra:
            return LocalizedString("Only Anubis transmitters have this channel, and support for it is still being tested. If readings stop, switch back to Phone App. The change applies the next time this app connects.", comment: "Warning before switching to the Anubis extra Bluetooth slot")
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
            Spacer()
            Text(value).foregroundColor(.secondary)
        }
    }
}

// MARK: - Battery details

struct G6BatteryDetailsView: View {

    let cgmManager: G6CGMManager

    var body: some View {
        List {
            if let battery = cgmManager.state.battery {
                Section {
                    row(
                        LocalizedString("Voltage A", comment: "Transmitter detail label for battery A"),
                        String(format: LocalizedString("%d mV", comment: "Voltage in millivolts (1: millivolts)"), battery.voltageAMillivolts)
                    )
                    HStack {
                        Text(LocalizedString("Voltage B", comment: "Transmitter detail label for battery B"))
                        Spacer()
                        Text(String(format: LocalizedString("%d mV", comment: "Voltage in millivolts (1: millivolts)"), battery.voltageBMillivolts))
                            .foregroundColor(battery.isLow ? .orange : .secondary)
                    }
                    row(
                        LocalizedString("Resistance", comment: "Transmitter detail label for battery resistance"),
                        String(Int(battery.resistance))
                    )
                    if let temperature = battery.temperature {
                        row(
                            LocalizedString("Temperature", comment: "Transmitter detail label for temperature"),
                            String(format: LocalizedString("%d °C", comment: "Temperature in Celsius (1: degrees)"), temperature)
                        )
                    }
                    row(
                        LocalizedString("Last checked", comment: "Transmitter detail label for last battery read"),
                        battery.date.formatted(date: .abbreviated, time: .shortened)
                    )
                } header: {
                    Text(LocalizedString("Battery", comment: "Transmitter details section header for battery"))
                } footer: {
                    if battery.isVeryLow {
                        Text(LocalizedString("Voltage B is very low. This transmitter may stop sending readings at any time, even during a session. Replace it as soon as you can.", comment: "Footer shown when battery B is very low"))
                    } else if battery.isLow {
                        Text(LocalizedString("Voltage B is getting low. The transmitter should finish the sensor you are wearing, but order a replacement now.", comment: "Footer shown when battery B is low"))
                    } else {
                        Text(LocalizedString("Battery B is the cell that runs down first and determines whether the transmitter can finish a session.", comment: "Footer explaining what battery B means"))
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
            Spacer()
            Text(value).foregroundColor(.secondary)
        }
    }
}

// MARK: - Session length (Anubis only)

/// Observes the manager so the saved length, the end-date preview and the
/// Save check stay current while the screen is open.
final class G6SensorLifeViewModel: ObservableObject, G6CGMManagerObserver {
    let cgmManager: G6CGMManager

    @Published private(set) var state: G6CGMManagerState

    init(cgmManager: G6CGMManager) {
        self.cgmManager = cgmManager
        state = cgmManager.state
        cgmManager.addStateObserver(self)
    }

    func g6CGMManagerDidUpdateState(_ manager: G6CGMManager) {
        DispatchQueue.main.async {
            self.state = manager.state
        }
    }
}

/// The session length is this app's own: the end date is the start plus the
/// length, so saving a new one moves the end of the sensor being worn too.
/// That is how a sensor still going strong gets extended, so it applies at
/// once; the screen says so, and asks first when the end would already be
/// past.
struct G6SensorLifeSettingsView: View {

    @StateObject private var viewModel: G6SensorLifeViewModel

    /// The wheel's value; nil follows the saved length until the user turns it.
    @State private var stagedDays: Int?
    @State private var confirmingEndInPast = false

    init(cgmManager: G6CGMManager) {
        _viewModel = StateObject(wrappedValue: G6SensorLifeViewModel(cgmManager: cgmManager))
    }

    private var savedDays: Int {
        viewModel.state.sensorLifeDays
    }

    private var days: Int {
        stagedDays ?? savedDays
    }

    private var isDirty: Bool {
        days != savedDays
    }

    /// When the running sensor ends with `days`; nil with no session.
    private func endDate(for days: Int) -> Date? {
        viewModel.state.sensorStartDate?.addingTimeInterval(.hours(24 * Double(days)))
    }

    private func daysText(_ days: Int) -> String {
        String(format: LocalizedString("%d days", comment: "Session length value (1: day count)"), days)
    }

    var body: some View {
        List {
            Section {
                HStack {
                    Text(LocalizedString("Current length", comment: "Label for the saved session length"))
                    Spacer()
                    Text(daysText(savedDays))
                        .foregroundColor(.secondary)
                }

                Picker(selection: Binding(get: { days }, set: { stagedDays = $0 })) {
                    ForEach(TransmitterManagerState.sensorLifeDaysRange, id: \.self) { value in
                        Text(String(
                            format: LocalizedString("%d days", comment: "Session length option (1: day count)"),
                            value
                        ))
                        .tag(value)
                    }
                } label: {
                    Text(LocalizedString("Session Length", comment: "Navigation title for sensor life settings"))
                }
                .pickerStyle(.wheel)
                .labelsHidden()
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    if let end = endDate(for: days) {
                        Text(String(
                            format: LocalizedString("This also changes the sensor you are wearing now. With %1$@ it ends on %2$@.", comment: "Session length footer while a session runs (1: length in days, 2: end date)"),
                            daysText(days),
                            end.formatted(date: .abbreviated, time: .shortened)
                        ))
                    }
                    Text(LocalizedString("Modified transmitters can keep a sensor running past the standard 10 days. This setting only changes when this app treats the session as finished; it does not change the sensor's accuracy. Sensor readings can drift the longer a sensor is worn, so check against a fingerstick meter if a reading does not match how you feel.", comment: "Footer explaining extended session length and its accuracy caveat"))
                }
            }

            // Applied explicitly: a wheel picker fires intermediate values
            // while scrolling, and each write hits persistent state.
            Button(action: saveTapped) {
                Text(LocalizedString("Save", comment: "Save session length button"))
            }
            .disabled(!isDirty)
            .buttonStyle(G6PrimaryButtonStyle())
            .listRowInsets(EdgeInsets())
        }
        .listStyle(.insetGrouped)
        .confirmationDialog(
            LocalizedString("Your sensor's end has already passed", comment: "Confirmation title when a shorter session length ends the current sensor"),
            isPresented: $confirmingEndInPast,
            titleVisibility: .visible
        ) {
            Button(LocalizedString("Save Anyway", comment: "Confirm a session length that ends the current sensor"), role: .destructive, action: save)
            Button(LocalizedString("Cancel", comment: "Cancel button"), role: .cancel) {}
        } message: {
            if let end = endDate(for: days) {
                Text(String(
                    format: LocalizedString("With %1$@, the sensor you are wearing ended on %2$@. It will show as expired and its expiry alerts go off right away.", comment: "Confirmation message when a shorter session length ends the current sensor (1: length in days, 2: end date)"),
                    daysText(days),
                    end.formatted(date: .abbreviated, time: .shortened)
                ))
            }
        }
    }

    private func saveTapped() {
        if let end = endDate(for: days), end <= Date() {
            confirmingEndInPast = true
        } else {
            save()
        }
    }

    private func save() {
        viewModel.cgmManager.setSensorLifeDays(days)
        stagedDays = nil
    }
}

// MARK: - Dexcom Share upload

struct G6ShareUploadSettingsView: View {

    let cgmManager: G6CGMManager

    @State private var isEnabled: Bool
    @State private var username: String = ""
    @State private var password: String = ""
    @State private var statusMessage: String?

    init(cgmManager: G6CGMManager) {
        self.cgmManager = cgmManager
        _isEnabled = State(initialValue: cgmManager.state.shareUploadEnabled)
    }

    var body: some View {
        List {
            Section {
                Toggle(LocalizedString("Upload to Dexcom Share", comment: "Toggle label for Share upload"), isOn: $isEnabled)
            } footer: {
                Text(LocalizedString("Turning this on sends your readings to Dexcom Share so people who follow you can see them in the Dexcom Follow app. It is optional, and your readings still work in this app without it.", comment: "Footer explaining Share upload"))
            }

            if isEnabled {
                Section {
                    TextField(LocalizedString("Username", comment: "Share account username field"), text: $username)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    SecureField(LocalizedString("Password", comment: "Share account password field"), text: $password)

                    Button(LocalizedString("Save Credentials", comment: "Button to save Share credentials")) {
                        save()
                    }
                    .disabled(username.isEmpty || password.isEmpty)
                } header: {
                    Text(LocalizedString("Dexcom Account", comment: "Section header for Share account"))
                } footer: {
                    Text(LocalizedString("Your username and password are stored in the iOS Keychain on this device only. They are never written into app settings, logs, or backups of this app's data.", comment: "Footer explaining Keychain credential storage"))
                }
            }

            if let statusMessage = statusMessage {
                Section {
                    Text(statusMessage).font(.subheadline)
                }
            }

        }
        .listStyle(.insetGrouped)
        .onChange(of: isEnabled) { newValue in
            cgmManager.setShareUploadEnabled(newValue)
            if !newValue {
                try? G6ShareCredentialStore(transmitterID: cgmManager.state.transmitterID).delete()
                username = ""
                password = ""
                statusMessage = LocalizedString("Upload turned off and saved credentials removed.", comment: "Status message after disabling Share upload")
            }
        }
    }

    private func save() {
        let store = G6ShareCredentialStore(transmitterID: cgmManager.state.transmitterID)
        do {
            try store.save(G6ShareCredentials(username: username, password: password))
            password = ""
            statusMessage = LocalizedString("Credentials saved to the Keychain.", comment: "Status message after saving Share credentials")
        } catch {
            statusMessage = LocalizedString("Could not save your credentials. Try again.", comment: "Status message when saving Share credentials fails")
        }
    }
}
