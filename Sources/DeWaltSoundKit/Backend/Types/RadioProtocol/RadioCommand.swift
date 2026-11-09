//
//  RadioCommand.swift
//  dewalt-sound-kit
//
//  Created by Damian Van de Kauter on 14/10/2026.
//

public enum RadioCommand {
    
    public static let audioParameters: UInt8 = 0x00
    public static let fmNowPlaying: UInt8 = 0x01
    public static let fmPreset: UInt8 = 0x02
    public static let fmScan: UInt8 = 0x03
    public static let dabNowPlaying: UInt8 = 0x07
    public static let dabPreset: UInt8 = 0x08
    public static let dabScan: UInt8 = 0x09
    public static let equalizerPreset: UInt8 = 0x10
    public static let status: UInt8 = 0x11
    public static let information: UInt8 = 0x12
    public static let dabStation: UInt8 = 0x15
    public static let statusRequest: UInt8 = 0x40
    public static let dabStationList: UInt8 = 0x41
    public static let albumArt: UInt8 = 0x51
    public static let connectivityAcknowledgement: UInt8 = 0x61
    public static let newConnectionRequest: UInt8 = 0x62
    public static let registerUserCode: UInt8 = 0x63
    public static let power: UInt8 = 0x66
    public static let powerStatus: UInt8 = 0x68
}
