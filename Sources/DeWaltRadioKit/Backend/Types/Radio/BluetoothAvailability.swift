//
//  BluetoothAvailability.swift
//  dewalt-radio-kit
//
//  Created by Damian Van de Kauter on 13/10/2026.
//

public enum BluetoothAvailability: Equatable, Sendable {
    
    case unknown
    case resetting
    case unsupported
    case unauthorized
    case poweredOff
    case poweredOn
}

extension BluetoothAvailability {
    
    public var description: String {
        switch self {
        case .unknown: "Checking Bluetooth…"
        case .resetting: "Bluetooth is resetting"
        case .unsupported: "Bluetooth LE is unavailable"
        case .unauthorized: "Bluetooth access is not authorized"
        case .poweredOff: "Bluetooth is turned off"
        case .poweredOn: "Bluetooth is available"
        }
    }
}
