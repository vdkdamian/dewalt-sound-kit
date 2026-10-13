//
//  RadioCommand.swift
//  dewalt-radio-kit
//
//  Created by Damian Van de Kauter on 14/10/2026.
//

public enum RadioCommand {
    
    public static let audioParameters: UInt8 = 0x00
    public static let status: UInt8 = 0x11
    public static let information: UInt8 = 0x12
    public static let statusRequest: UInt8 = 0x40
    public static let connectivityAcknowledgement: UInt8 = 0x61
    public static let newConnectionRequest: UInt8 = 0x62
    public static let registerUserCode: UInt8 = 0x63
    public static let powerStatus: UInt8 = 0x68
}
