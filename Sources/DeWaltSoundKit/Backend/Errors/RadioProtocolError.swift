//
//  RadioProtocolError.swift
//  dewalt-sound-kit
//
//  Created by Damian Van de Kauter on 14/10/2026.
//

import Foundation

public enum RadioProtocolError: Error, Equatable {
    
    case invalidAuthorizationCode
    case valueOutOfRange(String)
    case incompletePacket(command: UInt8, expected: Int, actual: Int)
    case invalidPayload(command: UInt8, field: String)
    case fragmentCommandMismatch(expected: UInt8, actual: UInt8)
    case fragmentedRecordTooLarge
}

extension RadioProtocolError: LocalizedError {
    
    public var errorDescription: String? {
        switch self {
        case .invalidAuthorizationCode:
            "The authorization code must contain exactly four digits."
        case let .valueOutOfRange(name):
            "The \(name) value is outside the documented range."
        case let .incompletePacket(command, expected, actual):
            "Packet 0x\(String(format: "%02X", command)) needs \(expected) bytes but received \(actual)."
        case let .invalidPayload(command, field):
            "Packet 0x\(String(format: "%02X", command)) contains an invalid \(field)."
        case let .fragmentCommandMismatch(expected, actual):
            "Fragment command mismatch: expected 0x\(String(format: "%02X", expected)), received 0x\(String(format: "%02X", actual))."
        case .fragmentedRecordTooLarge:
            "Fragmented record exceeded the documented safety limit."
        }
    }
}
