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
}
