import XCTest
@testable import DeWaltSoundKit

final class RadioProtocolTests: XCTestCase {
    func testConnectionAndStatusRequestEncoding() {
        XCTAssertEqual(RadioCommandEncoder.newConnectionRequest(), Data([0x62]))
        XCTAssertEqual(RadioCommandEncoder.statusRequest(), Data([0x40, 60]))
    }

    func testAuthorizationCodeEncodingUsesBigEndianValue() throws {
        XCTAssertEqual(
            try RadioCommandEncoder.registerUserCode("1234"),
            Data([0x63, 0x04, 0xD2, 0, 0, 0, 0, 0, 0, 0, 0])
        )
        XCTAssertEqual(
            try RadioCommandEncoder.registerUserCode("0007"),
            Data([0x63, 0, 7, 0, 0, 0, 0, 0, 0, 0, 0])
        )
    }

    func testAuthorizationCodeRejectsNonFourDigitValues() {
        XCTAssertThrowsError(try RadioCommandEncoder.registerUserCode("123"))
        XCTAssertThrowsError(try RadioCommandEncoder.registerUserCode("12a4"))
        XCTAssertThrowsError(try RadioCommandEncoder.registerUserCode("12345"))
    }

    func testAudioParameterEncodingPreservesAllValues() throws {
        XCTAssertEqual(
            try RadioCommandEncoder.audioParameters(volume: 31, treble: 5, middle: 3, bass: 2),
            Data([0x00, 31, 5, 3, 2])
        )
    }

    func testAudioParameterEncodingRejectsOutOfRangeValues() {
        XCTAssertThrowsError(
            try RadioCommandEncoder.audioParameters(volume: 32, treble: 0, middle: 0, bass: 0)
        )
        XCTAssertThrowsError(
            try RadioCommandEncoder.audioParameters(volume: 1, treble: 9, middle: 0, bass: 0)
        )
    }

    func testDecodesAudioParameters() throws {
        let response = try RadioResponseDecoder.decode(Data([0x00, 12, 2, 3, 4]))
        XCTAssertEqual(
            response,
            .audioParameters(AudioParameters(volume: 12, treble: 2, middle: 3, bass: 4))
        )
    }

    func testDecodesStatusWithoutInterpretingAmbiguousByte() throws {
        let response = try RadioResponseDecoder.decode(Data([0x11, 2, 34, 80, 3, 1, 17]))
        XCTAssertEqual(
            response,
            .status(StatusRecord(
                source: .dab,
                rawSource: 2,
                submode: 34,
                batteryLevel: 80,
                ambiguousStatus: 3,
                language: 1,
                dabStationCount: 17
            ))
        )
    }

    func testDecodesConnectivityAndPower() throws {
        XCTAssertEqual(
            try RadioResponseDecoder.decode(Data([0x61, 1])),
            .connectivity(.ack, rawValue: 1)
        )
        XCTAssertEqual(try RadioResponseDecoder.decode(Data([0x68, 0])), .power(false))
        XCTAssertEqual(try RadioResponseDecoder.decode(Data([0x68, 1])), .power(true))
    }

    func testIncompleteKnownPacketThrows() {
        XCTAssertThrowsError(try RadioResponseDecoder.decode(Data([0x11, 1, 2]))) { error in
            XCTAssertEqual(
                error as? RadioProtocolError,
                .incompletePacket(command: 0x11, expected: 7, actual: 3)
            )
        }
    }
}
