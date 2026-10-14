//
//  RadioState.swift
//  dewalt-sound-kit
//
//  Created by Damian Van de Kauter on 13/10/2026.
//

import struct Foundation.Data

public struct RadioState: Equatable, Sendable {
    
    public internal(set) var audioParameters: AudioParameters?
    public internal(set) var status: StatusRecord?
    public internal(set) var isPoweredOn: Bool?
    /// The INFO response layout is not documented, so the payload is preserved verbatim.
    public internal(set) var rawInformation: Data?

    public init(
        audioParameters: AudioParameters? = nil,
        status: StatusRecord? = nil,
        isPoweredOn: Bool? = nil,
        rawInformation: Data? = nil
    ) {
        self.audioParameters = audioParameters
        self.status = status
        self.isPoweredOn = isPoweredOn
        self.rawInformation = rawInformation
    }
}
