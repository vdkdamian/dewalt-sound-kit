//
//  RadioResponse.swift
//  dewalt-sound-kit
//
//  Created by Damian Van de Kauter on 13/10/2026.
//

import Foundation

public enum RadioResponse: Equatable, Sendable {
    
    case audioParameters(AudioParameters)
    case fmNowPlaying(FMStation)
    case fmPreset(FMStation)
    case dabNowPlaying(DABStation)
    case dabPreset(DABStation)
    case dabStation(DABStation)
    case equalizerPreset(EqualizerPreset?, rawValue: UInt8)
    case status(StatusRecord)
    case information(Data)
    /// Command 0x51 is preserved for investigation; its payload is not interpreted as artwork.
    case albumArt(Data)
    case connectivity(ConnectivityStatus?, rawValue: UInt8)
    case power(Bool)
    case unknown(command: UInt8, payload: Data)
}
