//
//  RadioCommandEncoder.swift
//  dewalt-radio-kit
//
//  Created by Damian Van de Kauter on 14/10/2026.
//

import Foundation

public enum RadioCommandEncoder {
    
    public static func newConnectionRequest() -> Data {
        Data([RadioCommand.newConnectionRequest])
    }

    public static func registerUserCode(_ code: String) throws -> Data {
        guard code.count == 4,
              code.unicodeScalars.allSatisfy({ CharacterSet.decimalDigits.contains($0) }),
              let numericCode = UInt16(code)
        else {
            throw RadioProtocolError.invalidAuthorizationCode
        }

        return Data([
            RadioCommand.registerUserCode,
            UInt8(numericCode >> 8),
            UInt8(numericCode & 0xFF),
            0, 0, 0, 0, 0, 0, 0, 0,
        ])
    }

    public static func statusRequest() -> Data {
        // The recovered shared application uses a 60-byte iOS application payload.
        Data([RadioCommand.statusRequest, 60])
    }

    public static func audioParameters(
        volume: UInt8,
        treble: UInt8,
        middle: UInt8,
        bass: UInt8
    ) throws -> Data {
        guard volume <= 31 else { throw RadioProtocolError.valueOutOfRange("volume") }
        guard treble <= 8 else { throw RadioProtocolError.valueOutOfRange("treble") }
        guard middle <= 8 else { throw RadioProtocolError.valueOutOfRange("middle") }
        guard bass <= 8 else { throw RadioProtocolError.valueOutOfRange("bass") }
        return Data([RadioCommand.audioParameters, volume, treble, middle, bass])
    }
}
