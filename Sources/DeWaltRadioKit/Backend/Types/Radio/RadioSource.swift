//
//  RadioSource.swift
//  dewalt-radio-kit
//
//  Created by Damian Van de Kauter on 13/10/2026.
//

public enum RadioSource: UInt8, Equatable, Sendable {
    
    case fm = 1
    case dab = 2
    case am = 3
    case auxiliary = 4
    case bluetooth = 5
    case off = 6
}

extension RadioSource {
    
    public var description: String {
        switch self {
        case .fm: "FM"
        case .dab: "DAB"
        case .am: "AM"
        case .auxiliary: "AUX"
        case .bluetooth: "Bluetooth audio"
        case .off: "Off"
        }
    }
}
