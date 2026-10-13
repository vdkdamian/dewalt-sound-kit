//
//  DiscoveredRadio.swift
//  dewalt-radio-kit
//
//  Created by Damian Van de Kauter on 13/10/2026.
//

import Foundation

public struct DiscoveredRadio: Identifiable, Equatable, Sendable {
    
    public let id: UUID
    public let name: String
    public let rssi: Int

    public init(id: UUID, name: String, rssi: Int) {
        self.id = id
        self.name = name
        self.rssi = rssi
    }
}
