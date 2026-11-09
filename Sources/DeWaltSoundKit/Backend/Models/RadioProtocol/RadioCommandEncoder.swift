//
//  RadioCommandEncoder.swift
//  dewalt-sound-kit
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

    public static func selectSource(_ source: RadioSource, language: UInt8 = 1) -> Data {
        Data([RadioCommand.status, source.rawValue, 0, 0, 0, language])
    }

    public static func selectFMFrequency(_ frequencyHundredthsMHz: Int) throws -> Data {
        var packet = Data([RadioCommand.fmNowPlaying, 0])
        packet.append(contentsOf: try frequencyDigits(frequencyHundredthsMHz))
        packet.append(contentsOf: repeatElement(0, count: 8))
        return packet
    }

    public static func selectFMPreset(_ preset: UInt8) throws -> Data {
        guard (1...12).contains(preset) else {
            throw RadioProtocolError.valueOutOfRange("FM preset")
        }
        return Data([RadioCommand.fmNowPlaying, preset] + Array(repeating: 0, count: 13))
    }

    public static func tuneFM(_ frequencyHundredthsMHz: Int) throws -> Data {
        Data([RadioCommand.fmScan, 0] + (try frequencyDigits(frequencyHundredthsMHz)))
    }

    public static func scanFM(upward: Bool) -> Data {
        Data([RadioCommand.fmScan, upward ? 1 : 2])
    }

    public static func storeFMPreset(
        _ preset: UInt8,
        frequencyHundredthsMHz: Int,
        name: String?
    ) throws -> Data {
        guard (1...12).contains(preset) else {
            throw RadioProtocolError.valueOutOfRange("FM preset")
        }
        var packet = Data([RadioCommand.fmPreset, preset])
        packet.append(contentsOf: try frequencyDigits(frequencyHundredthsMHz))
        let asciiName = (name ?? "").unicodeScalars
            .filter(\.isASCII)
            .prefix(8)
            .map { UInt8($0.value) }
        packet.append(contentsOf: asciiName)
        packet.append(contentsOf: repeatElement(0, count: 15 - packet.count))
        return packet
    }

    public static func selectDABStation(index: UInt8) -> Data {
        Data([RadioCommand.dabNowPlaying, 0, index, 0, 0, 0])
    }

    public static func selectDABPreset(_ preset: UInt8) throws -> Data {
        guard preset > 0 else { throw RadioProtocolError.valueOutOfRange("DAB preset") }
        return Data([RadioCommand.dabNowPlaying, preset, 0, 0, 0, 0])
    }

    public static func storeDABPreset(_ preset: UInt8, stationIndex: UInt8) throws -> Data {
        guard preset > 0 else { throw RadioProtocolError.valueOutOfRange("DAB preset") }
        return Data([RadioCommand.dabPreset, preset, stationIndex, 0, 0, 0])
    }

    public static func clearDABPreset(_ preset: UInt8) throws -> Data {
        try storeDABPreset(preset, stationIndex: 255)
    }

    public static func scanDAB() -> Data {
        Data([RadioCommand.dabScan, 0])
    }

    public static func requestDABStationList() -> Data {
        Data([RadioCommand.dabStationList, 0])
    }

    public static func equalizerPreset(_ preset: EqualizerPreset) -> Data {
        Data([RadioCommand.equalizerPreset, preset.rawValue])
    }

    public static func setPower(_ isOn: Bool) -> Data {
        Data([RadioCommand.power, isOn ? 1 : 0])
    }

    public static func powerStatusRequest() -> Data {
        Data([RadioCommand.powerStatus])
    }

    private static func frequencyDigits(_ frequencyHundredthsMHz: Int) throws -> [UInt8] {
        guard (0...99_999).contains(frequencyHundredthsMHz) else {
            throw RadioProtocolError.valueOutOfRange("FM frequency")
        }
        return String(format: "%05d", frequencyHundredthsMHz).utf8.map { $0 }
    }
}
