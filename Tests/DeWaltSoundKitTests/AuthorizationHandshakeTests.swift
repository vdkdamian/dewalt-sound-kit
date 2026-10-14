import XCTest
@testable import DeWaltSoundKit

final class AuthorizationHandshakeTests: XCTestCase {
    func testNewConnectionAckRequestsCode() throws {
        var handshake = AuthorizationHandshake()
        try handshake.begin(.newConnection)

        XCTAssertEqual(try handshake.receive(.ack, rawValue: 1), .codeRequired)
        XCTAssertEqual(handshake.phase, .codeRequired)
    }

    func testSavedCodeAckAuthorizesReconnection() throws {
        var handshake = AuthorizationHandshake()
        try handshake.begin(.savedCode)

        XCTAssertEqual(try handshake.receive(.ack, rawValue: 1), .authorized)
        XCTAssertEqual(handshake.phase, .authorized)
    }

    func testSavedCodeRejectionAllowsNewAttempt() throws {
        var handshake = AuthorizationHandshake()
        try handshake.begin(.savedCode)

        XCTAssertThrowsError(try handshake.receive(.nack, rawValue: 0)) { error in
            XCTAssertEqual(
                error as? RadioBluetoothError,
                .authorizationRejected(.nack, rawValue: 0)
            )
        }
        XCTAssertEqual(handshake.phase, .failed)

        XCTAssertNoThrow(try handshake.begin(.newConnection))
        XCTAssertEqual(handshake.phase, .waiting(.newConnection))
    }

    func testTimeoutFailsAndAllowsSavedCodeRetry() throws {
        var handshake = AuthorizationHandshake()
        try handshake.begin(.savedCode)

        XCTAssertEqual(handshake.timeout(), .authorizationTimedOut)
        XCTAssertEqual(handshake.phase, .failed)

        XCTAssertNoThrow(try handshake.begin(.savedCode))
        XCTAssertEqual(handshake.phase, .waiting(.savedCode))
    }

    func testOverlappingAttemptIsRejected() throws {
        var handshake = AuthorizationHandshake()
        try handshake.begin(.savedCode)

        XCTAssertThrowsError(try handshake.begin(.newConnection)) { error in
            XCTAssertEqual(error as? RadioBluetoothError, .authorizationAlreadyInProgress)
        }
        XCTAssertEqual(handshake.phase, .waiting(.savedCode))
    }

    func testResetClearsPendingAttemptForReconnection() throws {
        var handshake = AuthorizationHandshake()
        try handshake.begin(.savedCode)
        handshake.reset()

        XCTAssertEqual(handshake.phase, .idle)
        XCTAssertNoThrow(try handshake.begin(.savedCode))
    }
}
