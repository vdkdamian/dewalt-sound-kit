//
//  RadioBluetoothError.swift
//  dewalt-sound-kit
//
//  Created by Damian Van de Kauter on 14/10/2026.
//

import Foundation

public enum RadioBluetoothError: Error, Equatable {

    case bluetoothUnavailable(BluetoothAvailability)
    case radioUnavailable
    case radioNotReady
    case authorizationCodeNotRequested
    case notAuthorized
    case audioParametersUnavailable
    /// Connecting, discovery or enabling indications failed; the value is the full description.
    case connectionFailed(String)
    case authorizationRejected(ConnectivityStatus?, rawValue: UInt8)
    case authorizationTimedOut
    case authorizationAlreadyInProgress
    case commandTooLarge(limit: Int)
    case writeFailed(String)
    case disconnected(String)
}

extension RadioBluetoothError: LocalizedError {

    public var errorDescription: String? {
        switch self {
        case let .bluetoothUnavailable(availability):
            availability.description
        case .radioUnavailable:
            "The selected radio is no longer available."
        case .radioNotReady:
            "The radio is not ready for authorization."
        case .authorizationCodeNotRequested:
            "The radio is not waiting for an authorization code."
        case .notAuthorized:
            "Authorize the radio before sending commands."
        case .audioParametersUnavailable:
            "Wait for the radio's audio parameters before changing volume."
        case let .connectionFailed(description):
            description
        case let .authorizationRejected(status, rawValue):
            "Radio authorization failed: \(Self.connectivityDescription(status, rawValue: rawValue))"
        case .authorizationTimedOut:
            "Radio authorization timed out. Retry with the saved PIN or enter a new PIN."
        case .authorizationAlreadyInProgress:
            "A radio authorization attempt is already in progress."
        case let .commandTooLarge(limit):
            "Command is larger than the current BLE write limit (\(limit) bytes)."
        case let .writeFailed(description):
            "Bluetooth write failed: \(description)"
        case let .disconnected(description):
            "Disconnected: \(description)"
        }
    }

    private static func connectivityDescription(_ status: ConnectivityStatus?, rawValue: UInt8) -> String {
        switch status {
        case .nack: "request rejected"
        case .ack: "acknowledged"
        case .classicBluetoothStreaming: "Classic Bluetooth is streaming"
        case .timeout: "request timed out"
        case .noClassicBluetoothAddress: "no Classic Bluetooth address"
        case nil: "unknown status \(rawValue)"
        }
    }
}
