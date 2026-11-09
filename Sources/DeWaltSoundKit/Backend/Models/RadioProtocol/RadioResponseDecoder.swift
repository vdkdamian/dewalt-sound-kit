//
//  RadioResponseDecoder.swift
//  dewalt-sound-kit
//
//  Created by Damian Van de Kauter on 13/10/2026.
//

import Foundation

public enum RadioResponseDecoder {
    
    public static func decode(_ data: Data) throws -> RadioResponse {
        guard let command = data.first else {
            throw RadioProtocolError.incompletePacket(command: 0, expected: 1, actual: 0)
        }

        let bytes = [UInt8](data)
        switch command {
        case RadioCommand.audioParameters:
            try require(bytes, count: 5, command: command)
            return .audioParameters(AudioParameters(
                volume: bytes[1],
                treble: bytes[2],
                middle: bytes[3],
                bass: bytes[4]
            ))

        case RadioCommand.fmNowPlaying, RadioCommand.fmPreset:
            try require(bytes, count: 7, command: command)
            let station = FMStation(
                preset: bytes[1],
                frequencyHundredthsMHz: try decodeFrequency(bytes[2...6], command: command),
                name: decodeName(Data(bytes.dropFirst(7)))
            )
            return command == RadioCommand.fmNowPlaying ? .fmNowPlaying(station) : .fmPreset(station)

        case RadioCommand.dabNowPlaying, RadioCommand.dabPreset:
            try require(bytes, count: 3, command: command)
            let decoded = decodeDABName(Data(bytes.dropFirst(3)))
            let station = DABStation(
                preset: bytes[1],
                stationIndex: bytes[2],
                name: decoded.name,
                isActive: decoded.isActive
            )
            return command == RadioCommand.dabNowPlaying ? .dabNowPlaying(station) : .dabPreset(station)

        case RadioCommand.dabStation:
            try require(bytes, count: 2, command: command)
            let decoded = decodeDABName(Data(bytes.dropFirst(2)))
            return .dabStation(DABStation(
                preset: 0,
                stationIndex: bytes[1],
                name: decoded.name,
                isActive: decoded.isActive
            ))

        case RadioCommand.equalizerPreset:
            try require(bytes, count: 2, command: command)
            return .equalizerPreset(EqualizerPreset(rawValue: bytes[1]), rawValue: bytes[1])

        case RadioCommand.status:
            try require(bytes, count: 7, command: command)
            return .status(StatusRecord(
                source: RadioSource(rawValue: bytes[1]),
                rawSource: bytes[1],
                submode: bytes[2],
                batteryLevel: bytes[3],
                ambiguousStatus: bytes[4],
                language: bytes[5],
                dabStationCount: bytes[6]
            ))

        case RadioCommand.information:
            return .information(Data(bytes.dropFirst()))

        case RadioCommand.albumArt:
            return .albumArt(Data(bytes.dropFirst()))

        case RadioCommand.connectivityAcknowledgement:
            try require(bytes, count: 2, command: command)
            return .connectivity(ConnectivityStatus(rawValue: bytes[1]), rawValue: bytes[1])

        case RadioCommand.powerStatus:
            try require(bytes, count: 2, command: command)
            return .power(bytes[1] != 0)

        default:
            return .unknown(command: command, payload: Data(bytes.dropFirst()))
        }
    }

    private static func require(_ bytes: [UInt8], count: Int, command: UInt8) throws {
        guard bytes.count >= count else {
            throw RadioProtocolError.incompletePacket(
                command: command,
                expected: count,
                actual: bytes.count
            )
        }
    }

    private static func decodeFrequency(
        _ digits: ArraySlice<UInt8>,
        command: UInt8
    ) throws -> Int {
        // Empty preset slots are reported as five NUL bytes by the radio. Preserve them as a
        // zero-frequency station so the controller can remove/ignore that preset normally.
        if digits.allSatisfy({ $0 == 0 }) { return 0 }

        guard digits.allSatisfy({ (48...57).contains($0) }),
              let frequency = Int(String(decoding: digits, as: UTF8.self))
        else {
            throw RadioProtocolError.invalidPayload(
                command: command,
                field: "frequency"
            )
        }
        return frequency
    }

    private static func decodeName(_ data: Data) -> String? {
        guard !data.isEmpty else { return nil }
        let usableCount = data.count - (data.count % 2)
        guard usableCount > 0 else { return nil }
        let decoded = String(data: data.prefix(usableCount), encoding: .utf16BigEndian)?
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return decoded?.isEmpty == false ? decoded : nil
    }

    private static func decodeDABName(_ data: Data) -> (name: String, isActive: Bool) {
        let rawName = decodeName(data) ?? ""
        guard rawName.first == "?" else { return (rawName, true) }
        return (String(rawName.dropFirst()), false)
    }
}
