import XCTest
import TestKitShared
import TunnelCore

final class DNSMessageBuilderTests: XCTestCase {
    /// Independently generated expected response for the A query fixture:
    /// id 0x1234, QR/RD/RA, 1 question, 1 A answer 171.244.51.115 TTL 60,
    /// OPT echoed with UDP size 1232.
    static let expectedAResponse = TestSupport.data(hex:
        "12348180000100010000000103777777076578616d706c6503636f6d0000010001"
        + "c00c000100010000003c0004abf43373"
        + "00002904d0000000000000")

    func testAnswerMatchesIndependentlyBuiltPacket() throws {
        let message = try XCTUnwrap(DNSMessage.parse(DNSMessageParsingTests.queryAWithOPT))
        let response = message.answered(ipv4: "171.244.51.115", ipv6: nil)
        XCTAssertEqual(TestSupport.hexString(response), TestSupport.hexString(Self.expectedAResponse))
    }

    func testResponseFlagsCopyRDAndOpcode() throws {
        let message = try XCTUnwrap(DNSMessage.parse(DNSMessageParsingTests.queryAWithOPT))
        let response = message.emptyNoErrorResponse()
        let flags = TestSupport.uint16(response, at: 2)
        XCTAssertEqual(flags & 0x8000, 0x8000, "QR set")
        XCTAssertEqual(flags & 0x0100, 0x0100, "RD copied")
        XCTAssertEqual(flags & 0x0080, 0x0080, "RA set")
        XCTAssertEqual(flags & 0x000F, 0, "rcode NOERROR")

        let noRD = TestSupport.query(name: "example.com", type: DNSTypeNumber.a, rd: false)
        let parsed = try XCTUnwrap(DNSMessage.parse(noRD))
        let noRDResponse = parsed.emptyNoErrorResponse()
        XCTAssertEqual(TestSupport.uint16(noRDResponse, at: 2) & 0x0100, 0, "RD stays clear")
    }

    func testIDIsEchoed() throws {
        let query = TestSupport.query(name: "example.com", type: DNSTypeNumber.a, id: 0xBEEF)
        let message = try XCTUnwrap(DNSMessage.parse(query))
        let response = message.emptyNoErrorResponse()
        XCTAssertEqual(TestSupport.uint16(response, at: 0), 0xBEEF)
    }

    func testServFailAndFormErr() throws {
        let message = try XCTUnwrap(DNSMessage.parse(DNSMessageParsingTests.queryAWithOPT))
        XCTAssertEqual(TestSupport.uint16(message.servFailResponse(), at: 2) & 0x000F, 2)
        XCTAssertEqual(TestSupport.uint16(message.formErrResponse(), at: 2) & 0x000F, 1)
        XCTAssertEqual(TestSupport.uint16(message.servFailResponse(), at: 6), 0, "no answers")
    }

    func testEmptyNoErrorHasNoAnswersButEchoesOPT() throws {
        let message = try XCTUnwrap(DNSMessage.parse(DNSMessageParsingTests.queryAWithOPT))
        let response = message.emptyNoErrorResponse()
        XCTAssertEqual(TestSupport.uint16(response, at: 6), 0, "ancount 0")
        XCTAssertEqual(TestSupport.uint16(response, at: 10), 1, "OPT echoed")
        // Minimal OPT: root name + type 41 + UDP size 1232 + no options.
        let tail = Array([UInt8](response).suffix(11))
        XCTAssertEqual(tail, [0x00, 0x00, 0x29, 0x04, 0xD0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
    }

    func testAAAARecord() throws {
        let query = TestSupport.query(name: "api.example.com", type: DNSTypeNumber.aaaa)
        let message = try XCTUnwrap(DNSMessage.parse(query))
        let response = message.answered(ipv4: nil, ipv6: "2001:db8::1")
        XCTAssertEqual(TestSupport.uint16(response, at: 6), 1, "one answer")
        let parsed = try XCTUnwrap(DNSMessage.parse(response))
        XCTAssertEqual(parsed.questions.first?.name, "api.example.com")
        // Last 16 bytes of the answer rdata are the IPv6 address.
        let expected = IPValidator.ipv6Bytes("2001:db8::1")
        XCTAssertEqual(Array([UInt8](response).suffix(16)), expected)
    }

    func testMappedHostWithoutAddressGetsEmptyNoError() throws {
        let aQuery = try XCTUnwrap(DNSMessage.parse(
            TestSupport.query(name: "api.example.com", type: DNSTypeNumber.a)))
        XCTAssertEqual(TestSupport.uint16(aQuery.answered(ipv4: nil, ipv6: "2001:db8::1"), at: 6), 0)

        let aaaaQuery = try XCTUnwrap(DNSMessage.parse(
            TestSupport.query(name: "api.example.com", type: DNSTypeNumber.aaaa)))
        XCTAssertEqual(TestSupport.uint16(aaaaQuery.answered(ipv4: "10.0.0.1", ipv6: nil), at: 6), 0)
    }

    func testType65OnMappedHostIsEmptyNoError() throws {
        let message = try XCTUnwrap(DNSMessage.parse(DNSMessageParsingTests.queryHTTPS))
        let response = message.answered(ipv4: "10.0.0.1", ipv6: nil)
        XCTAssertEqual(TestSupport.uint16(response, at: 6), 0, "no answer for HTTPS type")
        XCTAssertEqual(TestSupport.uint16(response, at: 2) & 0x000F, 0)
        XCTAssertEqual(TestSupport.uint16(response, at: 10), 0, "query had no OPT")
    }

    func testQuestionSectionIsEchoedByteForByte() throws {
        let message = try XCTUnwrap(DNSMessage.parse(DNSMessageParsingTests.queryAWithOPT))
        let response = message.emptyNoErrorResponse()
        XCTAssertEqual(
            Array([UInt8](response)[12..<message.questionSection.count + 12]),
            message.questionSection
        )
    }
}
