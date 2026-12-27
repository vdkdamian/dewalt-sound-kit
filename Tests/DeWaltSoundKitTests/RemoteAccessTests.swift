import XCTest
@testable import DeWaltSoundKit

final class RemoteAccessTests: XCTestCase {
    private func pair(_ device: UUID = UUID()) throws -> (phone: RemoteAccess.Key, server: RemoteAccess.Key) {
        let phone = RemoteAccess.Pairing(), server = RemoteAccess.Pairing()
        return (try phone.key(with: server.publicKey, room: "room", device: device),
                try server.key(with: phone.publicKey, room: "room", device: device))
    }

    func testBothSidesShareTheKey() throws {
        let (phone, server) = try pair()
        let request = RemoteAccess.Request(path: "radio/volume", body: Data(#"{"volume":9}"#.utf8))
        let sealed = try phone.seal(request)
        XCTAssertEqual(RemoteAccess.device(of: sealed), phone.device)
        XCTAssertNil(sealed.range(of: Data("volume".utf8)))
        XCTAssertEqual(try server.openRequest(sealed), request)
        let response = RemoteAccess.Response(status: 200, body: Data("ok".utf8))
        let answer = try server.seal(response, to: request.id)
        XCTAssertEqual(try phone.openResponse(answer, to: request.id), response)
        let stored = RemoteAccess.Key(rawRepresentation: phone.rawRepresentation, device: phone.device)
        XCTAssertEqual(try stored.openResponse(answer, to: request.id), response)
    }

    func testRejectsChangedSwappedAndForeignMessages() throws {
        let (phone, server) = try pair()
        let request = RemoteAccess.Request(path: "radio")
        let sealed = try phone.seal(request)
        for index in [0, 20, sealed.count - 1] {
            var changed = sealed
            changed[index] ^= 1
            XCTAssertThrowsError(try server.openRequest(changed))
        }
        XCTAssertThrowsError(try pair(phone.device).server.openRequest(sealed))
        XCTAssertThrowsError(try server.openRequest(Data(sealed.prefix(10))))
        let answer = try server.seal(RemoteAccess.Response(status: 200, body: Data()), to: request.id)
        XCTAssertThrowsError(try phone.openResponse(answer, to: UUID()))
        // A request cannot be sent back as if it were the answer.
        XCTAssertThrowsError(try phone.openResponse(Data(sealed.dropFirst(16)), to: request.id))
    }

    func testRelayRequiresHTTPS() {
        XCTAssertEqual(RemoteAccess.relay(" relay.example.dev/ ")?.absoluteString, "https://relay.example.dev")
        for address in ["", "http://relay.example.dev", "https://user:pass@relay.example.dev", "relay.example.dev/path", "ftp://a"] {
            XCTAssertNil(RemoteAccess.relay(address))
        }
    }
}
