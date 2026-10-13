//
//  PacketReassembler.swift
//  dewalt-radio-kit
//
//  Created by Damian Van de Kauter on 13/10/2026.
//

import Foundation

public struct PacketReassembler: Sendable {
    
    public static let maximumRecordLength = 200

    private var baseCommand: UInt8?
    private var buffer = Data()

    public init() {}

    public mutating func reset() {
        baseCommand = nil
        buffer.removeAll(keepingCapacity: true)
    }

    /// Returns a complete packet or `nil` while continuation fragments are pending.
    public mutating func consume(_ fragment: Data) throws -> Data? {
        guard let marker = fragment.first else {
            throw RadioProtocolError.incompletePacket(command: 0, expected: 1, actual: 0)
        }

        if let expected = baseCommand {
            let continuationMarker = expected | 0x80
            guard marker == continuationMarker || marker == expected else {
                reset()
                throw RadioProtocolError.fragmentCommandMismatch(expected: expected, actual: marker)
            }

            buffer.append(contentsOf: fragment.dropFirst())
            guard buffer.count <= Self.maximumRecordLength else {
                reset()
                throw RadioProtocolError.fragmentedRecordTooLarge
            }

            if marker == expected {
                let completed = buffer
                reset()
                return completed
            }
            return nil
        }

        guard marker & 0x80 != 0 else { return fragment }

        let command = marker & 0x7F
        baseCommand = command
        buffer = Data([command])
        buffer.append(contentsOf: fragment.dropFirst())
        guard buffer.count <= Self.maximumRecordLength else {
            reset()
            throw RadioProtocolError.fragmentedRecordTooLarge
        }
        return nil
    }
}
