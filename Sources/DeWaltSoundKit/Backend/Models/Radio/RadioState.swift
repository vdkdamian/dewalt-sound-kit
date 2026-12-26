//
//  RadioState.swift
//  dewalt-sound-kit
//
//  Created by Damian Van de Kauter on 13/10/2026.
//

import Foundation

public struct RadioState: Equatable, Sendable {
    
    public internal(set) var audioParameters: AudioParameters?
    public internal(set) var currentFMStation: FMStation?
    public internal(set) var fmPresets: [FMStation]
    public internal(set) var currentDABStation: DABStation?
    public internal(set) var dabPresets: [DABStation]
    public internal(set) var dabStations: [DABStation]
    public internal(set) var equalizerPreset: EqualizerPreset?
    public internal(set) var status: StatusRecord?
    public internal(set) var isPoweredOn: Bool?
    /// The INFO response layout is not documented, so the payload is preserved verbatim.
    public internal(set) var rawInformation: Data?

    public init(
        audioParameters: AudioParameters? = nil,
        currentFMStation: FMStation? = nil,
        fmPresets: [FMStation] = [],
        currentDABStation: DABStation? = nil,
        dabPresets: [DABStation] = [],
        dabStations: [DABStation] = [],
        equalizerPreset: EqualizerPreset? = nil,
        status: StatusRecord? = nil,
        isPoweredOn: Bool? = nil,
        rawInformation: Data? = nil
    ) {
        self.audioParameters = audioParameters
        self.currentFMStation = currentFMStation
        self.fmPresets = fmPresets
        self.currentDABStation = currentDABStation
        self.dabPresets = dabPresets
        self.dabStations = dabStations
        self.equalizerPreset = equalizerPreset
        self.status = status
        self.isPoweredOn = isPoweredOn
        self.rawInformation = rawInformation
    }

    public var favorites: [RadioFavorite] {
        fmPresets.map(RadioFavorite.fm) + dabPresets.map(RadioFavorite.dab)
    }

    public func isCurrent(_ favorite: RadioFavorite) -> Bool {
        guard status?.source == favorite.source else { return false }
        return switch favorite {
        case let .fm(station): currentFMStation?.frequencyHundredthsMHz == station.frequencyHundredthsMHz
        case let .dab(station): currentDABStation?.stationIndex == station.stationIndex
        }
    }

    /// The favorite after or before the current station, wrapping around at the ends.
    /// Starts at the first or last favorite when the current station is not one.
    public func adjacentFavorite(forward: Bool) -> RadioFavorite? {
        let favorites = favorites
        guard favorites.count > 1 else { return nil }
        guard let index = favorites.firstIndex(where: isCurrent) else {
            return forward ? favorites.first : favorites.last
        }
        return favorites[(index + (forward ? 1 : favorites.count - 1)) % favorites.count]
    }

    /// The FM or DAB station that is on, without song information. Nil for other sources.
    public var nowPlaying: NowPlaying? {
        guard isPoweredOn != false else { return nil }
        let station: String
        switch status?.source {
        case .fm:
            guard let fm = currentFMStation else { return nil }
            let name = fm.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            station = name.isEmpty ? fm.formattedFrequency : name
        case .dab:
            guard let dab = currentDABStation else { return nil }
            let name = dab.name.trimmingCharacters(in: .whitespacesAndNewlines)
            station = name.isEmpty ? "Station \(dab.stationIndex)" : name
        default: return nil
        }
        return NowPlaying(station: station, source: status?.source == .fm ? "FM" : "DAB",
                          volume: audioParameters.map { Int($0.volume) },
                          battery: status.map { Int($0.batteryLevel) },
                          canSkip: favorites.count > 1)
    }

    /// The Android client forms these values by concatenating the decimal values of INFO bytes 1/2
    /// and 3/4. They are identifiers, not enough evidence for a marketing model name or semver.
    public var modelIdentifier: String? {
        decimalPair(at: 0)
    }

    public var firmwareVersionIdentifier: String? {
        decimalPair(at: 2)
    }

    private func decimalPair(at index: Int) -> String? {
        guard let rawInformation, rawInformation.count >= index + 2 else { return nil }
        let bytes = [UInt8](rawInformation)
        return Int("\(bytes[index])\(bytes[index + 1])").map(String.init)
    }
}
