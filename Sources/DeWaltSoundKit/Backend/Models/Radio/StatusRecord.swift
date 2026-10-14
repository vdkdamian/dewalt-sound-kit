//
//  StatusRecord.swift
//  dewalt-sound-kit
//
//  Created by Damian Van de Kauter on 13/10/2026.
//

public struct StatusRecord: Equatable, Sendable {
    
    public let source: RadioSource?
    public let rawSource: UInt8
    public let submode: UInt8
    public let batteryLevel: UInt8
    /// The research calls this byte both `power` and a battery-state value.
    /// It is intentionally exposed without an interpretation.
    public let ambiguousStatus: UInt8
    public let language: UInt8
    public let dabStationCount: UInt8

    public init(
        source: RadioSource?,
        rawSource: UInt8,
        submode: UInt8,
        batteryLevel: UInt8,
        ambiguousStatus: UInt8,
        language: UInt8,
        dabStationCount: UInt8
    ) {
        self.source = source
        self.rawSource = rawSource
        self.submode = submode
        self.batteryLevel = batteryLevel
        self.ambiguousStatus = ambiguousStatus
        self.language = language
        self.dabStationCount = dabStationCount
    }
}
