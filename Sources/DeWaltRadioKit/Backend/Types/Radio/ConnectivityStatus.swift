//
//  ConnectivityStatus.swift
//  dewalt-radio-kit
//
//  Created by Damian Van de Kauter on 13/10/2026.
//

public enum ConnectivityStatus: UInt8, Equatable, Sendable {
    
    case nack = 0
    case ack = 1
    case classicBluetoothStreaming = 2
    case timeout = 3
    case noClassicBluetoothAddress = 4
}
