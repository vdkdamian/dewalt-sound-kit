//
//  RadioStations.swift
//  dewalt-sound-kit
//

import Foundation

public struct FMStation: Codable, Identifiable, Equatable, Sendable {

    public let preset: UInt8
    /// The five protocol digits interpreted as hundredths of a MHz (for example 9870 is 98.70 MHz).
    public let frequencyHundredthsMHz: Int
    public let name: String?

    public var id: String { "fm-\(preset)-\(frequencyHundredthsMHz)" }

    public var formattedFrequency: String {
        String(format: "%.2f MHz", Double(frequencyHundredthsMHz) / 100)
    }

    public init(preset: UInt8, frequencyHundredthsMHz: Int, name: String?) {
        self.preset = preset
        self.frequencyHundredthsMHz = frequencyHundredthsMHz
        self.name = name
    }
}

public struct DABStation: Codable, Identifiable, Equatable, Sendable {

    public let preset: UInt8
    public let stationIndex: UInt8
    public let name: String
    public let isActive: Bool
    private enum CodingKeys: String, CodingKey { case preset, stationIndex, name, isActive = "active" }

    public var id: String { "dab-\(preset)-\(stationIndex)" }

    public init(preset: UInt8, stationIndex: UInt8, name: String, isActive: Bool = true) {
        self.preset = preset
        self.stationIndex = stationIndex
        self.name = name
        self.isActive = isActive
    }
}

public enum RadioFavorite: Identifiable, Equatable, Sendable {
    case fm(FMStation)
    case dab(DABStation)

    public var id: String {
        switch self {
        case let .fm(station): "favorite-\(station.id)"
        case let .dab(station): "favorite-\(station.id)"
        }
    }

    public var source: RadioSource {
        switch self {
        case .fm: .fm
        case .dab: .dab
        }
    }
}

public enum EqualizerPreset: UInt8, Equatable, Sendable {
    case indoor = 0
    case outdoor = 1
}
