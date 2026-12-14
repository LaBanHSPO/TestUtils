import XCTest
import TestKitShared
import TunnelCore

final class DNSResolverLogicTests: XCTestCase {
    private let mapped = MatchTable(entries: [
        HostEntry(hostname: "stag-mm-oms.viettelpost.vn", ipv4: "171.244.51.115"),
        HostEntry(hostname: "*.wild.example.com", ipv4: "10.0.0.8"),
        HostEntry(hostname: "api.example.com", ipv4: "10.0.0.7"),
        HostEntry(hostname: "v6.example.com", ipv4: "", ipv6: "2001:db8::5"),
        HostEntry(hostname: "bücher.de", ipv4: "10.0.0.9")
    ])

    private func decision(name: String, type: UInt16, table: MatchTable? = nil) throws -> DNSPacketDecision {
        let raw = TestSupport.query(name: name, type: type)
        let message = try XCTUnwrap(DNSMessage.parse(raw))
        return DNSResolverLogic.decide(message, table: table ?? mapped)
    }

    func testMappedExactA() throws {
        let result = try decision(name: "stag-mm-oms.viettelpost.vn", type: DNSTypeNumber.a)
        guard case .answer(let data) = result else { return XCTFail("expected answer") }
        let parsed = try XCTUnwrap(DNSMessage.parse(data))
        XCTAssertEqual(parsed.rcode, 0)
        XCTAssertEqual(TestSupport.uint16(data, at: 6), 1, "one answer")
        XCTAssertEqual(Array([UInt8](data).suffix(4)), [171, 244, 51, 115])
    }

    func testMappedNameIsCaseInsensitiveWithTrailingDot() throws {
        let result = try decision(name: "STAG-MM-OMS.ViettelPost.VN.", type: DNSTypeNumber.a)
        guard case .answer(let data) = result else { return XCTFail("expected answer") }
        XCTAssertEqual(TestSupport.uint16(data, at: 6), 1)
    }

    func testMappedWildcardSubdomain() throws {
        let result = try decision(name: "a.b.wild.example.com", type: DNSTypeNumber.a)
        guard case .answer(let data) = result else { return XCTFail("expected answer") }
        XCTAssertEqual(Array([UInt8](data).suffix(4)), [10, 0, 0, 8])
    }

    func testWildcardApexIsForwarded() throws {
        XCTAssertEqual(try decision(name: "wild.example.com", type: DNSTypeNumber.a), .forward)
    }

    func testUnmappedNameIsForwarded() throws {
        XCTAssertEqual(try decision(name: "www.google.com", type: DNSTypeNumber.a), .forward)
        // Only api.example.com is mapped, so a deeper name must not be answered.
        XCTAssertEqual(try decision(name: "x.api.example.com", type: DNSTypeNumber.a), .forward)
        XCTAssertEqual(try decision(name: "example.com", type: DNSTypeNumber.a), .forward)
    }

    func testMappedHostHTTPSRecordGetsEmptyNoError() throws {
        guard case .answer(let data) = try decision(name: "api.example.com", type: DNSTypeNumber.https) else {
            return XCTFail("expected answer")
        }
        XCTAssertEqual(TestSupport.uint16(data, at: 6), 0)
        XCTAssertEqual(TestSupport.uint16(data, at: 2) & 0x000F, 0)
    }

    func testMappedHostOtherTypesGetEmptyNoError() throws {
        for type in [DNSTypeNumber.txt, DNSTypeNumber.mx, DNSTypeNumber.any, UInt16(65534)] {
            guard case .answer(let data) = try decision(name: "api.example.com", type: type) else {
                return XCTFail("expected answer for type \(type)")
            }
            XCTAssertEqual(TestSupport.uint16(data, at: 6), 0, "no answers for type \(type)")
        }
    }

    func testAAAAWithNoIPv6IsEmptyNoError() throws {
        guard case .answer(let data) = try decision(name: "api.example.com", type: DNSTypeNumber.aaaa) else {
            return XCTFail("expected answer")
        }
        XCTAssertEqual(TestSupport.uint16(data, at: 6), 0)
        XCTAssertEqual(TestSupport.uint16(data, at: 2) & 0x000F, 0)
    }

    func testIPv6OnlyEntryAnswersAAAA() throws {
        guard case .answer(let data) = try decision(name: "v6.example.com", type: DNSTypeNumber.aaaa) else {
            return XCTFail("expected answer")
        }
        XCTAssertEqual(TestSupport.uint16(data, at: 6), 1)
        XCTAssertEqual(Array([UInt8](data).suffix(16)), IPValidator.ipv6Bytes("2001:db8::5"))
    }

    func testIPv6OnlyEntryDoesNotAnswerA() throws {
        guard case .answer(let data) = try decision(name: "v6.example.com", type: DNSTypeNumber.a) else {
            return XCTFail("expected answer")
        }
        XCTAssertEqual(TestSupport.uint16(data, at: 6), 0)
        XCTAssertEqual(TestSupport.uint16(data, at: 2) & 0x000F, 0)
    }

    func testPunycodeNameMatchesIDNEntry() throws {
        let result = try decision(name: "xn--bcher-kva.de", type: DNSTypeNumber.a)
        guard case .answer(let data) = result else { return XCTFail("expected answer") }
        XCTAssertEqual(Array([UInt8](data).suffix(4)), [10, 0, 0, 9])
    }

    func testMultipleQuestionsGetFormErr() throws {
        let raw = TestSupport.query(
            name: "api.example.com",
            type: DNSTypeNumber.a,
            extraQuestions: ["www.example.com"]
        )
        let message = try XCTUnwrap(DNSMessage.parse(raw))
        guard case .answer(let data) = DNSResolverLogic.decide(message, table: mapped) else {
            return XCTFail("expected FORMERR answer")
        }
        XCTAssertEqual(TestSupport.uint16(data, at: 2) & 0x000F, 1, "rcode FORMERR")
        XCTAssertEqual(TestSupport.uint16(data, at: 6), 0)
    }

    func testZeroQuestionsGetFormErr() throws {
        let raw = Data([0x12, 0x34, 0x01, 0x00, 0, 0, 0, 0, 0, 0, 0, 0])
        let message = try XCTUnwrap(DNSMessage.parse(raw))
        guard case .answer(let data) = DNSResolverLogic.decide(message, table: mapped) else {
            return XCTFail("expected FORMERR")
        }
        XCTAssertEqual(TestSupport.uint16(data, at: 2) & 0x000F, 1)
    }

    func testResponsePacketIsDropped() throws {
        let raw = try XCTUnwrap(DNSMessage.parse(DNSMessageBuilderTests.expectedAResponse))
        XCTAssertEqual(DNSResolverLogic.decide(raw, table: mapped), .drop)
    }

    func testNonINClassIsForwarded() throws {
        var raw = TestSupport.query(name: "api.example.com", type: DNSTypeNumber.a)
        // qclass is the last two bytes of the question.
        raw[raw.count - 1] = 3 // CH
        let message = try XCTUnwrap(DNSMessage.parse(raw))
        XCTAssertEqual(DNSResolverLogic.decide(message, table: mapped), .forward)
    }

    func testMalformedPacketIsDropped() {
        XCTAssertEqual(DNSResolverLogic.decide(rawPacket: Data([1, 2, 3]), table: mapped), .drop)
        XCTAssertEqual(
            DNSResolverLogic.decide(rawPacket: DNSMessageParsingTests.pointerLoop, table: mapped),
            .drop
        )
    }

    func testEmptyTableForwardsEverything() throws {
        let empty = MatchTable(entries: [])
        XCTAssertEqual(try decision(name: "api.example.com", type: DNSTypeNumber.a, table: empty), .forward)
    }
}
