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

    func testSourceAndTuningCommandsMatchRecoveredLayouts() throws {
        XCTAssertEqual(
            RadioCommandEncoder.selectSource(.dab, language: 1),
            Data([0x11, 0x02, 0, 0, 0, 1])
        )
        XCTAssertEqual(
            try RadioCommandEncoder.tuneFM(9_870),
            Data([0x03, 0, 0x30, 0x39, 0x38, 0x37, 0x30])
        )
        XCTAssertEqual(RadioCommandEncoder.scanFM(upward: true), Data([0x03, 1]))
        XCTAssertEqual(RadioCommandEncoder.scanFM(upward: false), Data([0x03, 2]))
        XCTAssertEqual(RadioCommandEncoder.scanDAB(), Data([0x09, 0]))
        XCTAssertEqual(RadioCommandEncoder.requestDABStationList(), Data([0x41, 0]))
        XCTAssertEqual(RadioCommandEncoder.setPower(true), Data([0x66, 1]))
        XCTAssertEqual(RadioCommandEncoder.setPower(false), Data([0x66, 0]))
        XCTAssertEqual(RadioCommandEncoder.powerStatusRequest(), Data([0x68]))
    }

    func testPresetAndEqualizerCommandsMatchRecoveredLayouts() throws {
        XCTAssertEqual(
            try RadioCommandEncoder.selectFMPreset(12),
            Data([0x01, 12] + Array(repeating: 0, count: 13))
        )
        XCTAssertEqual(
            RadioCommandEncoder.selectDABStation(index: 7),
            Data([0x07, 0, 7, 0, 0, 0])
        )
        XCTAssertEqual(
            try RadioCommandEncoder.clearDABPreset(3),
            Data([0x08, 3, 255, 0, 0, 0])
        )
        XCTAssertEqual(
            RadioCommandEncoder.equalizerPreset(.outdoor),
            Data([0x10, 1])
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

    func testDecodesFMStationAndPresetName() throws {
        let response = try RadioResponseDecoder.decode(Data([
            0x02, 4, 0x30, 0x39, 0x38, 0x37, 0x30,
            0x00, 0x52, 0x00, 0x6F, 0x00, 0x63, 0x00, 0x6B,
        ]))
        XCTAssertEqual(
            response,
            .fmPreset(FMStation(preset: 4, frequencyHundredthsMHz: 9_870, name: "Rock"))
        )
    }

    func testDecodesEmptyFMPresetWithoutTreatingItAsMalformed() throws {
        XCTAssertEqual(
            try RadioResponseDecoder.decode(Data([0x02, 4, 0, 0, 0, 0, 0])),
            .fmPreset(FMStation(preset: 4, frequencyHundredthsMHz: 0, name: nil))
        )
    }

    func testInvalidFMFrequencyIsNotReportedAsAnIncompletePacket() {
        XCTAssertThrowsError(
            try RadioResponseDecoder.decode(Data([0x02, 4, 1, 2, 3, 4, 5]))
        ) { error in
            XCTAssertEqual(
                error as? RadioProtocolError,
                .invalidPayload(command: 0x02, field: "frequency")
            )
        }
    }

    func testDecodesDABRecordsAndInactiveMarker() throws {
        XCTAssertEqual(
            try RadioResponseDecoder.decode(Data([
                0x15, 7, 0x00, 0x3F, 0x00, 0x4E, 0x00, 0x65, 0x00, 0x77, 0x00, 0x73,
            ])),
            .dabStation(DABStation(preset: 0, stationIndex: 7, name: "News", isActive: false))
        )
        XCTAssertEqual(
            try RadioResponseDecoder.decode(Data([0x10, 1])),
            .equalizerPreset(.outdoor, rawValue: 1)
        )
    }

    func testAlbumArtCommandRemainsOpaque() throws {
        XCTAssertEqual(
            try RadioResponseDecoder.decode(Data([0x51, 1, 2, 3])),
            .albumArt(Data([1, 2, 3]))
        )
    }

    func testInformationIdentifiersFollowAndroidBytePairFormatting() {
        let state = RadioState(rawInformation: Data([0, 2, 1, 4]))
        XCTAssertEqual(state.modelIdentifier, "2")
        XCTAssertEqual(state.firmwareVersionIdentifier, "14")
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
