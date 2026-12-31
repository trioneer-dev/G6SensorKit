//
//  PeripheralManager+G5.swift
//  xDripG5
//
//  Copyright © 2017 LoopKit Authors. All rights reserved.
//

import CoreBluetooth
import os.log


private let log = OSLog(category: "PeripheralManager+G5")


extension PeripheralManager {
    private func getCharacteristicWithUUID(_ uuid: CGMServiceCharacteristicUUID) -> CBCharacteristic? {
        return peripheral.getCharacteristicWithUUID(uuid)
    }

    func setNotifyValue(_ enabled: Bool,
        for characteristicUUID: CGMServiceCharacteristicUUID,
        timeout: TimeInterval = 2) throws
    {
        guard let characteristic = getCharacteristicWithUUID(characteristicUUID) else {
            throw PeripheralManagerError.unknownCharacteristic
        }

        try setNotifyValue(enabled, for: characteristic, timeout: timeout)
    }

    func readMessage<R: TransmitterRxMessage>(
        for characteristicUUID: CGMServiceCharacteristicUUID,
        timeout: TimeInterval = 2
    ) throws -> R
    {
        guard let characteristic = getCharacteristicWithUUID(characteristicUUID) else {
            throw PeripheralManagerError.unknownCharacteristic
        }

        var capturedResponse: R?

        try runCommand(timeout: timeout) {
            addCondition(.valueUpdate(characteristic: characteristic, matching: { (data) -> Bool in
                guard let value = data else {
                    return false
                }

                guard let response = R(data: value) else {
                    // We don't recognize the contents. Keep listening.
                    return false
                }

                capturedResponse = response
                return true
            }))

            peripheral.readValue(for: characteristic)
        }

        guard let response = capturedResponse else {
            // TODO: This is an "unknown value" issue, not a timeout
            if let value = characteristic.value {
                log.error("Unknown response data: %{public}@", value.hexadecimalString)
            }
            throw PeripheralManagerError.timeout
        }

        return response
    }

    /// - Throws: PeripheralManagerError
    func writeMessage<T: RespondableMessage>(_ message: T,
        for characteristicUUID: CGMServiceCharacteristicUUID,
        type: CBCharacteristicWriteType = .withResponse,
        timeout: TimeInterval = 2
    ) throws -> T.Response
    {
        guard let characteristic = getCharacteristicWithUUID(characteristicUUID) else {
            throw PeripheralManagerError.unknownCharacteristic
        }

        var capturedResponse: T.Response?

        try runCommand(timeout: timeout) {
            if case .withResponse = type {
                addCondition(.write(characteristic: characteristic))
            }

            if characteristic.isNotifying {
                addCondition(.valueUpdate(characteristic: characteristic, matching: { (data) -> Bool in
                    guard let value = data else {
                        return false
                    }

                    guard let response = T.Response(data: value) else {
                        // We don't recognize the contents. Keep listening.
                        return false
                    }

                    capturedResponse = response
                    return true
                }))
            }

            peripheral.writeValue(message.data, for: characteristic, type: type)
        }

        guard let response = capturedResponse else {
            // TODO: This is an "unknown value" issue, not a timeout
            if let value = characteristic.value {
                log.error("Unknown response data: %{public}@", value.hexadecimalString)
            }
            throw PeripheralManagerError.timeout
        }

        return response
    }

    /// Writes a message and waits for a response that satisfies `matching`.
    ///
    /// The generic `writeMessage` accepts the first value that parses as the
    /// expected type. On the authentication characteristic that is unsafe: a
    /// value cached from an earlier exchange parses perfectly well but answers
    /// a token we no longer hold, and is indistinguishable from a real reply
    /// except by its contents. Matching on the contents means a stale value is
    /// skipped and we keep waiting for the one that answers us.
    func writeMessage<R: TransmitterRxMessage>(
        _ message: TransmitterTxMessage,
        for characteristicUUID: CGMServiceCharacteristicUUID,
        expecting: R.Type,
        matching: @escaping (R) -> Bool,
        type: CBCharacteristicWriteType = .withResponse,
        timeout: TimeInterval = 2
    ) throws -> R
    {
        guard let characteristic = getCharacteristicWithUUID(characteristicUUID) else {
            throw PeripheralManagerError.unknownCharacteristic
        }

        var capturedResponse: R?
        var rejected: [String] = []
        var unparsed: [String] = []

        // What arrived in place of the reply, for the log.
        func logUnusedReplies() {
            if rejected.isEmpty, unparsed.isEmpty {
                log.error("No value at all arrived on %{public}@ while waiting for %{public}@",
                          String(describing: characteristicUUID), String(describing: R.self))
                return
            }
            if !rejected.isEmpty {
                log.error("Discarded %{public}@ non-matching response(s): %{public}@",
                          String(rejected.count), rejected.joined(separator: ", "))
            }
            if !unparsed.isEmpty {
                log.error("Discarded %{public}@ value(s) that are not %{public}@: %{public}@",
                          String(unparsed.count), String(describing: R.self), unparsed.joined(separator: ", "))
            }
        }

        do {
            try runCommand(timeout: timeout) {
                if case .withResponse = type {
                    addCondition(.write(characteristic: characteristic))
                }

                addCondition(.valueUpdate(characteristic: characteristic, matching: { data in
                    guard let value = data else { return false }

                    guard let response = R(data: value) else {
                        unparsed.append(value.hexadecimalString)
                        return false
                    }

                    guard matching(response) else {
                        rejected.append(value.hexadecimalString)
                        return false
                    }

                    capturedResponse = response
                    return true
                }))

                peripheral.writeValue(message.data, for: characteristic, type: type)
            }
        } catch PeripheralManagerError.timeout {
            // A timeout throws from here, before the check below.
            logUnusedReplies()
            throw PeripheralManagerError.timeout
        }

        guard let response = capturedResponse else {
            logUnusedReplies()
            throw PeripheralManagerError.timeout
        }

        return response
    }

    /// - Throws: PeripheralManagerError
    func writeMessage(_ message: TransmitterTxMessage,
        for characteristicUUID: CGMServiceCharacteristicUUID,
        type: CBCharacteristicWriteType = .withResponse,
        timeout: TimeInterval = 2) throws
    {
        guard let characteristic = getCharacteristicWithUUID(characteristicUUID) else {
            throw PeripheralManagerError.unknownCharacteristic
        }

        try writeValue(message.data, for: characteristic, type: type, timeout: timeout)
    }

    /// Subscribes to a characteristic's notifications without expecting a
    /// response to anything — the passive session's only use of the radio.
    /// - Throws: TransmitterError.controlError
    func listenToCharacteristic(_ characteristic: CGMServiceCharacteristicUUID) throws {
        do {
            try setNotifyValue(true, for: characteristic)
        } catch let error {
            throw TransmitterError.controlError("Error enabling notification for \(characteristic): \(error)")
        }
    }
}


fileprivate extension CBPeripheral {
    func getServiceWithUUID(_ uuid: TransmitterServiceUUID) -> CBService? {
        return services?.itemWithUUIDString(uuid.rawValue)
    }

    func getCharacteristicForServiceUUID(_ serviceUUID: TransmitterServiceUUID, withUUIDString UUIDString: String) -> CBCharacteristic? {
        guard let characteristics = getServiceWithUUID(serviceUUID)?.characteristics else {
            return nil
        }

        return characteristics.itemWithUUIDString(UUIDString)
    }

    func getCharacteristicWithUUID(_ uuid: CGMServiceCharacteristicUUID) -> CBCharacteristic? {
        return getCharacteristicForServiceUUID(.cgmService, withUUIDString: uuid.rawValue)
    }
}
