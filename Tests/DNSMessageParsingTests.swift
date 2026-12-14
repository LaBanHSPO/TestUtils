import XCTest
import TestKitShared
import TunnelCore

final class DNSMessageParsingTests: XCTestCase {
    // Fixtures are real-shaped packets; the hex strings were captured/generated
    // independently of the Swift code (see plan phase 2).
    static let queryAWithOPT = TestSupport.data(hex:
        "12340100000100000000000103777777076578616d706c6503636f6d000001000100002904d0000000000000")
    static let queryHTTPS = TestSupport.data(hex:
        "abcd0100000100000000000003617069076578616d706c6503636f6d0000410001")
    static let pointerLoop = TestSupport.data(hex: "000101000001000000000000c00c00010001")

    func testParsesAQueryWithOPT() throws {
        let message = try XCTUnwrap(DNSMessage.parse(Self.queryAWithOPT))
        XCTAssertEqual(message.id, 0x1234)
        XCTAssertFalse(message.isResponse)
        XCTAssertEqual(message.opcode, 0)
        XCTAssertEqual(message.questions.count, 1)
        XCTAssertEqual(message.question?.name, "www.example.com")
        XCTAssertEqual(message.question?.type, DNSTypeNumber.a)
        XCTAssertEqual(message.question?.qclass, 1)
        XCTAssertTrue(message.hasOPTRecord)
        XCTAssertEqual(message.optUDPSize, 1232)
    }

    func testParsesHTTPSQuery() throws {
        let message = try XCTUnwrap(DNSMessage.parse(Self.queryHTTPS))
        XCTAssertEqual(message.question?.name, "api.example.com")
        XCTAssertEqual(message.question?.type, DNSTypeNumber.https)
        XCTAssertFalse(message.hasOPTRecord)
        XCTAssertNil(message.optUDPSize)
    }

    func testRejectsCompressionPointerLoop() {
        XCTAssertNil(DNSMessage.parse(Self.pointerLoop))
    }

    func testEveryTruncationIsRejectedWithoutCrashing() {
        let fixture = Self.queryAWithOPT
        for length in 0..<fixture.count {
            let truncated = fixture.prefix(length)
            XCTAssertNil(DNSMessage.parse(Data(truncated)), "prefix \(length) should not parse")
        }
        XCTAssertNotNil(DNSMessage.parse(fixture))
    }

    func testRejectsReservedLabelType() {
        // A label bytes pattern of 0x80 (top bits 10) is reserved.
        var bytes = [UInt8](Self.queryHTTPS)
        bytes[12] = 0x80
        XCTAssertNil(DNSMessage.parse(Data(bytes)))
    }

    func testRejectsOversizedName() {
        // Build a name with 300 bytes of labels (over the 255-byte cap).
        var bytes: [UInt8] = [0x00, 0x01, 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0]
        for _ in 0..<5 {
            bytes.append(63)
            bytes.append(contentsOf: [UInt8](repeating: 0x61, count: 63))
        }
        bytes.append(contentsOf: [0x00, 0x00, 0x01, 0x00, 0x01])
        XCTAssertNil(DNSMessage.parse(Data(bytes)))
    }

    func testRejectsGarbageHeaderCounts() {
        var bytes = [UInt8](Self.queryHTTPS)
        bytes[4] = 0xFF // qdcount 65280
        XCTAssertNil(DNSMessage.parse(Data(bytes)))
    }

    func testRejectsNonDNSPayload() {
        XCTAssertNil(DNSMessage.parse(Data()))
        XCTAssertNil(DNSMessage.parse(Data([0x00, 0x01, 0x02])))
        XCTAssertNil(DNSMessage.parse(TestSupport.data(hex: "deadbeefdeadbeefdeadbeef")))
    }
}
