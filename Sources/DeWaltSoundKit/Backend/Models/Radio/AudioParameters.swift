//
//  AudioParameters.swift
//  dewalt-sound-kit
//
//  Created by Damian Van de Kauter on 13/10/2026.
//

public struct AudioParameters: Equatable, Sendable {
    
    public let volume: UInt8
    public let treble: UInt8
    public let middle: UInt8
    public let bass: UInt8

    public init(volume: UInt8, treble: UInt8, middle: UInt8, bass: UInt8) {
        self.volume = volume
        self.treble = treble
        self.middle = middle
        self.bass = bass
    }
}
