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
        XCTAssertEqual(try song(0)?.startedAt, now)
        XCTAssertEqual(try song(0)?.endsAt, now.addingTimeInterval(180))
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
        XCTAssertNotNil(result?.1.endsAt)
        let unknownLength = Data(#"[{"artist":"Band","channel":"stubru","title":"Song","playtime":"2026-12-17T00:48:08.684000+01:00"}]"#.utf8)
        let untimed = try XCTUnwrap(Playlist.decodeBelgianPlay(unknownLength, station: "StuBru", source: "DAB", now: now)?.1)
        XCTAssertEqual(untimed.title, "Song")
        XCTAssertNil(untimed.endsAt)
        XCTAssertNil(try Playlist.decodeBelgianPlay(data, station: "MNM", source: "DAB", now: now))
        XCTAssertNil(try Playlist.decodeBelgianPlay(data, station: "StuBru", source: "DAB", now: now.addingTimeInterval(180)))
    }

    func testNowPlayingDecodesStateFromOlderServer() throws {
        let old = try JSONDecoder().decode(NowPlaying.self, from: Data(#"{"station":"Joe","source":"DAB"}"#.utf8))
        XCTAssertEqual(old, NowPlaying(station: "Joe", source: "DAB"))
        let radio = NowPlaying(station: "Joe", source: "DAB", volume: 9, battery: 80, canSkip: true)
        let song = NowPlaying(station: "Joe", source: "DAB", title: "Test", artist: "Band").with(radio: radio)
        XCTAssertEqual(song.title, "Test")
        XCTAssertEqual(song.volume, 9)
        XCTAssertEqual(try JSONDecoder().decode(NowPlaying.self, from: JSONEncoder().encode(song)), song)
    }

    func testFavoritesStepAcrossBandsAndWrap() {
        func status(_ source: RadioSource) -> StatusRecord {
            StatusRecord(source: source, rawSource: source.rawValue, submode: 0, batteryLevel: 70,
                         ambiguousStatus: 0, language: 0, dabStationCount: 0)
        }
        let fm = FMStation(preset: 1, frequencyHundredthsMHz: 9870, name: nil)
        let joe = DABStation(preset: 1, stationIndex: 4, name: "JOE")
        let mnm = DABStation(preset: 2, stationIndex: 9, name: "MNM")
        var state = RadioState(currentFMStation: fm, fmPresets: [fm], currentDABStation: joe,
                               dabPresets: [joe, mnm], status: status(.dab))
        XCTAssertEqual(state.adjacentFavorite(forward: true), .dab(mnm))
        XCTAssertEqual(state.adjacentFavorite(forward: false), .fm(fm))
        XCTAssertEqual(state.nowPlaying, NowPlaying(station: "JOE", source: "DAB", battery: 70, canSkip: true))
        state.status = status(.fm)
        XCTAssertEqual(state.adjacentFavorite(forward: false), .dab(mnm))
        XCTAssertEqual(state.nowPlaying?.station, "98.70 MHz")
        state.currentFMStation = FMStation(preset: 0, frequencyHundredthsMHz: 10000, name: nil)
        XCTAssertEqual(state.adjacentFavorite(forward: true), .fm(fm))
        XCTAssertEqual(state.adjacentFavorite(forward: false), .dab(mnm))
        state.dabPresets = []
        XCTAssertNil(state.adjacentFavorite(forward: true))
        XCTAssertEqual(state.nowPlaying?.canSkip, false)
        state.isPoweredOn = false
        XCTAssertNil(state.nowPlaying)
    }

    func testRoutePrefersFirstAnswerAndRemembersIt() async {
        let routes = RouteSelector()
        let none = await routes.select { _ in false }
        XCTAssertNil(none)
        let away = await routes.select { $0 == .remote }
        XCTAssertEqual(away, .remote)
        let remembered = await routes.select { _ in false }
        XCTAssertEqual(remembered, .remote)
        await routes.forget()
        let home = await routes.select { route in
            if route == .remote { try? await Task.sleep(for: .seconds(30)) }
            return !Task.isCancelled
        }
        XCTAssertEqual(home, .home)
    }

    func testRemoteRouteExpires() async {
        let routes = RouteSelector(remoteLifetime: .zero)
        _ = await routes.select { $0 == .remote }
        let route = await routes.select { $0 == .home }
        XCTAssertEqual(route, .home)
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

    func testSnapshotTellsWhetherOnlyTheRadioIsAway() throws {
        func snapshot(_ state: String, desired: String = "connected", bluetooth: String = "poweredOn",
                      radio: String = "\"08C481F8-FDE1-4589-AE09-103AF1EA33BD\"", updated: String = "null") throws -> ServerSnapshot {
            let json = """
            {"connection":{"state":"\(state)","bluetoothAvailability":"\(bluetooth)","desiredState":"\(desired)"},
             "configuredRadioID":\(radio),"stateIsLive":false,"lastUpdated":\(updated),
             "state":{"dabStations":[],"dabPresets":[],"fmPresets":[]}}
            """
            return try JSONDecoder().decode(ServerSnapshot.self, from: Data(json.utf8))
        }
        XCTAssertTrue(try snapshot("unavailable").radioIsAway)
        XCTAssertTrue(try snapshot("scanning").radioIsAway)
        XCTAssertFalse(try snapshot("connected").radioIsAway)
        XCTAssertFalse(try snapshot("unavailable", bluetooth: "poweredOff").radioIsAway)
        XCTAssertFalse(try snapshot("disconnected", desired: "released").radioIsAway)
        XCTAssertFalse(try snapshot("disconnected", radio: "null").radioIsAway)
        XCTAssertNil(try snapshot("unavailable").stateDate)
        XCTAssertEqual(try snapshot("unavailable", updated: "1798580000").stateDate, Date(timeIntervalSince1970: 1_798_580_000))
    }
    #endif
}
