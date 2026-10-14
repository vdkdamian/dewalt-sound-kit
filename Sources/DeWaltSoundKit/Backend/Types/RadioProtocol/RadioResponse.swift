//
//  RadioResponse.swift
//  dewalt-sound-kit
//
//  Created by Damian Van de Kauter on 13/10/2026.
//

import Foundation

public enum RadioResponse: Equatable, Sendable {
    
    case audioParameters(AudioParameters)
    case status(StatusRecord)
    case information(Data)
    case connectivity(ConnectivityStatus?, rawValue: UInt8)
    case power(Bool)
    case unknown(command: UInt8, payload: Data)
}
