//
//  RadioConnectionState.swift
//  dewalt-radio-kit
//
//  Created by Damian Van de Kauter on 13/10/2026.
//

public enum RadioConnectionState: Equatable, Sendable {
    
    case disconnected
    case scanning
    case connecting
    case discoveringServices
    case discoveringCharacteristics
    case enablingIndications
    case awaitingPairingAcknowledgement
    case authorizationCodeRequired
    case authorizing
    case authorized
    case disconnecting
    case failed(String)
}

extension RadioConnectionState {
    
    public var description: String {
        switch self {
        case .disconnected: "Disconnected"
        case .scanning: "Scanning…"
        case .connecting: "Connecting…"
        case .discoveringServices: "Discovering services…"
        case .discoveringCharacteristics: "Discovering characteristics…"
        case .enablingIndications: "Enabling indications…"
        case .awaitingPairingAcknowledgement: "Waiting for radio…"
        case .authorizationCodeRequired: "Enter the code shown on the radio"
        case .authorizing: "Authorizing…"
        case .authorized: "Connected and authorized"
        case .disconnecting: "Disconnecting…"
        case let .failed(message): "Error: \(message)"
        }
    }
}
