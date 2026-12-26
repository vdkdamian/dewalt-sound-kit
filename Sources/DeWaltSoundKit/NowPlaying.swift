import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Shared ActivityKit content state and LAN now-playing representation.
public struct NowPlaying: Codable, Hashable, Sendable {
    public let station: String
    public let source: String
    public let title: String?
    public let artist: String?
    /// Known only when the playlist reports the duration of the current song.
    public let startedAt: Date?
    public let endsAt: Date?

    // Radio state next to the song. Optional, so state from an older server still decodes.
    public var volume: Int?
    public var battery: Int?
    public var canSkip: Bool?

    public init(station: String, source: String, title: String? = nil, artist: String? = nil,
                startedAt: Date? = nil, endsAt: Date? = nil,
                volume: Int? = nil, battery: Int? = nil, canSkip: Bool? = nil) {
        self.station = station
        self.source = source
        self.title = title
        self.artist = artist
        self.startedAt = startedAt
        self.endsAt = endsAt
        self.volume = volume
        self.battery = battery
        self.canSkip = canSkip
    }

    public func isSameStation(as other: NowPlaying) -> Bool {
        station == other.station && source == other.source
    }

    /// Keeps the song and takes the volume, battery and favorites from `radio`.
    public func with(radio: NowPlaying) -> NowPlaying {
        var value = self
        value.volume = radio.volume
        value.battery = radio.battery
        value.canSkip = radio.canSkip
        return value
    }

    public var headline: String { title ?? station }
    public var detail: String { [artist, title == nil ? source : station].compactMap { $0 }.joined(separator: " · ") }
}

public actor Playlist {
    private struct Feed: Decodable {
        struct Track: Decodable {
            struct Artist: Decodable { let name: String }
            let title: String
            let artist: Artist
            let played_at: String
            let duration: Int
        }
        let played_tracks: [Track]
    }

    private var cache: [String: (until: Date, song: NowPlaying?)] = [:]
    public init() {}

    static func host(for station: String) -> String? {
        switch station.lowercased().filter({ $0.isLetter || $0.isNumber }) {
        case "qmusic", "qmusicbe": "api.qmusic.be"
        case "joe", "joefm", "joebe": "api.joe.be"
        default: nil
        }
    }

    static func decode(_ data: Data, station: String, source: String, now: Date) throws -> (Date, NowPlaying)? {
        let feed = try JSONDecoder().decode(Feed.self, from: data)
        guard let track = feed.played_tracks.first,
              let start = ISO8601DateFormatter().date(from: track.played_at),
              start <= now, !track.title.isEmpty, !track.artist.name.isEmpty else { return nil }
        let end = start.addingTimeInterval(Double(track.duration))
        guard now < end else { return nil }
        return (end, NowPlaying(station: station, source: source, title: track.title, artist: track.artist.name,
                                startedAt: start, endsAt: end))
    }

    private struct BelgianPlay: Decodable {
        struct Track: Decodable {
            struct Spotify: Decodable { let length: Double? }
            let spotify: Spotify?
        }
        let channel, artist, title, playtime: String
        let track: Track?
    }

    static func channel(for station: String) -> String? {
        var name = station.lowercased().filter { $0.isLetter || $0.isNumber }
        if name.hasPrefix("vrt") { name.removeFirst(3) }
        switch name {
        case "stubru", "studiobrussel", "studiobrusselbelgie": return "stubru"
        case "stubrudetijdloze", "stubrutijdloze", "detijdloze": return "stubru-tijdloze"
        case "mnm", "radio1", "radio2", "klara": return name
        case "mnmhits": return "mnm-hits"
        case "klaracontinuo": return "klara-continuo"
        case "radio2benebene", "benebene": return "radio2-benebene"
        default: return nil
        }
    }

    static func belgianFeedURL(_ channel: String, now: Date) -> URL? {
        // The playlist query expects local Belgian wall time. Replies include the UTC offset.
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Europe/Brussels")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return URL(string: "https://nuopderadio.be/api/until?channel=\(channel)&n=1&timestamp=\(formatter.string(from: now))")
    }

    static func decodeBelgianPlay(_ data: Data, station: String, source: String, now: Date) throws -> (Date, NowPlaying)? {
        guard let play = try JSONDecoder().decode([BelgianPlay].self, from: data).first,
              play.channel == channel(for: station), !play.title.isEmpty, !play.artist.isEmpty else { return nil }
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let start = parser.date(from: play.playtime) ?? ISO8601DateFormatter().date(from: play.playtime),
              start <= now else { return nil }
        // Some live recordings have no catalogue match. Limit those to a short window.
        let length = play.track?.spotify?.length
        let end = start.addingTimeInterval(min(length ?? 240, 900))
        guard now < end else { return nil }
        let timed = length.map { $0 <= 900 } ?? false
        return (end, NowPlaying(station: station, source: source, title: play.title, artist: play.artist,
                                startedAt: timed ? start : nil, endsAt: timed ? end : nil))
    }

    /// Looks up the song for a broadcast and keeps its radio state.
    public func current(_ broadcast: NowPlaying) async -> NowPlaying {
        await current(station: broadcast.station, source: broadcast.source).with(radio: broadcast)
    }

    public func current(station: String, source: String) async -> NowPlaying {
        let fallback = NowPlaying(station: station, source: source)
        guard ["FM", "DAB"].contains(source) else { return fallback }
        let key = source + station
        if let entry = cache[key], entry.until > Date() { return entry.song ?? fallback }
        let channel = Self.channel(for: station)
        let endpoint: URL?
        if let channel {
            endpoint = Self.belgianFeedURL(channel, now: Date())
        } else if let host = Self.host(for: station) {
            endpoint = URL(string: "https://\(host)/2.0/tracks/plays?limit=1")
        } else { return fallback }
        guard let url = endpoint else { return fallback }
        cache = [key: (Date().addingTimeInterval(15), nil)]
        do {
            let (data, response) = try await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 5))
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { return fallback }
            let decode = channel == nil ? Self.decode : Self.decodeBelgianPlay
            guard let (end, song) = try decode(data, station, source, Date()) else { return fallback }
            cache[key] = (min(end, Date().addingTimeInterval(30)), song)
            return song
        } catch { return fallback }
    }
}
