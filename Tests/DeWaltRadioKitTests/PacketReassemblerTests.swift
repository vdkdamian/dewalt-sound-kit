import XCTest
@testable import DeWaltRadioKit

final class PacketReassemblerTests: XCTestCase {
    func testPassesThroughSinglePacket() throws {
        var reassembler = PacketReassembler()
        let packet = Data([0x11, 1, 2, 3, 4, 5, 6])
        XCTAssertEqual(try reassembler.consume(packet), packet)
    }

    func testReassemblesContinuationFragments() throws {
        var reassembler = PacketReassembler()

        XCTAssertNil(try reassembler.consume(Data([0x95, 0x01, 0x02])))
        XCTAssertNil(try reassembler.consume(Data([0x95, 0x03, 0x04])))
        XCTAssertEqual(
            try reassembler.consume(Data([0x15, 0x05, 0x06])),
            Data([0x15, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06])
        )
    }

    func testMismatchedFragmentThrowsAndResets() throws {
        var reassembler = PacketReassembler()
        XCTAssertNil(try reassembler.consume(Data([0x95, 0x01])))
        XCTAssertThrowsError(try reassembler.consume(Data([0x91, 0x02]))) { error in
            XCTAssertEqual(
                error as? RadioProtocolError,
                .fragmentCommandMismatch(expected: 0x15, actual: 0x91)
            )
        }

        let packet = Data([0x68, 1])
        XCTAssertEqual(try reassembler.consume(packet), packet)
    }

    func testOversizedFragmentedRecordThrows() throws {
        var reassembler = PacketReassembler()
        var first = Data([0x95])
        first.append(Data(repeating: 0x01, count: 199))
        XCTAssertNil(try reassembler.consume(first))
        XCTAssertThrowsError(try reassembler.consume(Data([0x95, 0x02]))) { error in
            XCTAssertEqual(error as? RadioProtocolError, .fragmentedRecordTooLarge)
        }
    }
}
