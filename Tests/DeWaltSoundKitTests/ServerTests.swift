import XCTest
@testable import DeWaltSoundKit

final class ServerTests: XCTestCase {
    func testPlaylistRequiresKnownStationAndCurrentPlay() throws {
        XCTAssertEqual(Playlist.host(for: " Q-Music "), "api.qmusic.be")
        XCTAssertEqual(Playlist.host(for: "JOE fm"), "api.joe.be")
        XCTAssertNil(Playlist.host(for: "Joe 80s"))
        let data = Data(#"{"played_tracks":[{"played_at":"2026-01-01T10:00:00+01:00","duration":180,"title":"Test","artist":{"name":"Band"}}]}"#.utf8)
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-01-01T09:00:00Z"))
        func song(_ offset: Double) throws -> NowPlaying? {
            try Playlist.decode(data, station: "Joe", source: "DAB", now: now.addingTimeInterval(offset))?.1
        }
        XCTAssertNil(try song(-1))
        XCTAssertEqual(try song(0)?.headline, "Test")
        XCTAssertEqual(try song(179)?.detail, "Band · Joe")
        XCTAssertNil(try song(180))
    }

    func testStudioBrusselAliasesAndTiming() throws {
        for label in ["StuBru", "Studio Brussel", " VRT Studio Brussel ", "VRT StuBru"] {
            XCTAssertEqual(Playlist.channel(for: label), "stubru")
        }
        XCTAssertEqual(Playlist.channel(for: "StuBru De Tijdloze"), "stubru-tijdloze")
        XCTAssertNil(Playlist.channel(for: "StuBru Extra"))
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-16T23:49:00Z"))
        XCTAssertTrue(try XCTUnwrap(Playlist.belgianFeedURL("stubru", now: now)).absoluteString.hasSuffix("2026-12-17T00:49:00"))
        let data = Data(#"[{"artist":"Band","channel":"stubru","title":"Song","playtime":"2026-12-17T00:48:08.684000+01:00","track":{"spotify":{"length":226.413}}}]"#.utf8)
        let result = try Playlist.decodeBelgianPlay(data, station: "StuBru", source: "DAB", now: now)
        XCTAssertEqual(result?.1.detail, "Band · StuBru")
        XCTAssertNil(try Playlist.decodeBelgianPlay(data, station: "MNM", source: "DAB", now: now))
        XCTAssertNil(try Playlist.decodeBelgianPlay(data, station: "StuBru", source: "DAB", now: now.addingTimeInterval(180)))
    }

    #if canImport(Darwin)
    func testServerOrigin() throws {
        XCTAssertEqual(try RadioServer.endpoint("pi.local").absoluteString, "http://pi.local:8080")
        XCTAssertEqual(try RadioServer.endpoint("https://pi.local/").absoluteString, "https://pi.local")
        for address in ["", "http://user:pass@pi.local", "file:///tmp", "pi.local/other", "pi.local:99999"] {
            XCTAssertThrowsError(try RadioServer.endpoint(address))
        }
    }

    func testSnapshotMapsServerNamesAndPresets() throws {
        let json = """
        {"connection":{"state":"connected","bluetoothAvailability":"poweredOn","desiredState":"connected"},
         "stateIsLive":true,"state":{"source":"dab","volume":17,"batteryLevel":88,
         "equalizer":{"bass":2,"middle":3,"treble":4,"preset":"outdoor"},
         "currentDABStation":{"preset":2,"stationIndex":4,"name":"JOE","active":true},
         "dabStations":[{"preset":0,"stationIndex":8,"name":"Test","active":false}],
         "dabPresets":[],"fmPresets":[{"preset":1,"frequencyHundredthsMHz":9800}]}}
        """
        let snapshot = try JSONDecoder().decode(ServerSnapshot.self, from: Data(json.utf8))
        XCTAssertEqual(snapshot.connectionState, .authorized)
        XCTAssertEqual(snapshot.availability, .poweredOn)
        XCTAssertEqual(snapshot.radioState.currentDABStation?.name, "JOE")
        XCTAssertEqual(snapshot.radioState.audioParameters?.volume, 17)
        XCTAssertEqual(snapshot.radioState.status?.source, .dab)
        XCTAssertEqual(snapshot.radioState.equalizerPreset, .outdoor)
        XCTAssertEqual(snapshot.radioState.dabStations.first?.isActive, false)
        XCTAssertEqual(snapshot.radioState.favorites.count, 1)
    }
    #endif
}
