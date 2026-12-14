import XCTest
import TestKitShared
import TunnelCore

final class IPv4UDPPacketTests: XCTestCase {
    static let queryPacket = TestSupport.data(hex:
        "45000048000000004011a88e0a010203c612000114e900350034b6c6"
        + "12340100000100000000000103777777076578616d706c6503636f6d000001000100002904d0000000000000")
    /// Independently generated reply for `queryPacket`: addresses and ports
    /// swapped, same payload, recomputed IPv4 and UDP checksums.
    static let expectedReply = TestSupport.data(hex:
        "45000048000000004011a88ec61200010a010203003514e90034b6c6"
        + "12340100000100000000000103777777076578616d706c6503636f6d000001000100002904d0000000000000")

    func testParsesQueryPacket() throws {
        let packet = try XCTUnwrap(IPv4UDPPacket.parse([UInt8](Self.queryPacket)))
        XCTAssertEqual(packet.sourceAddress, [10, 1, 2, 3])
        XCTAssertEqual(packet.destinationAddress, [198, 18, 0, 1])
        XCTAssertEqual(packet.sourcePort, 5353)
        XCTAssertEqual(packet.destinationPort, 53)
        XCTAssertEqual(packet.payload.count, 44)
        XCTAssertNotNil(DNSMessage.parse(Data(packet.payload)))
    }

    func testBuildMatchesIndependentBytes() throws {
        let packet = try XCTUnwrap(IPv4UDPPacket.parse([UInt8](Self.queryPacket)))
        let reply = IPv4UDPPacket.build(packet.reversed())
        XCTAssertEqual(TestSupport.hexString(Data(reply)), TestSupport.hexString(Self.expectedReply))
    }

    func testChecksumsAreValidAndIndependent() {
        XCTAssertTrue(IPv4UDPPacket.hasValidIPv4Checksum([UInt8](Self.queryPacket)))
        XCTAssertTrue(IPv4UDPPacket.hasValidUDPChecksum([UInt8](Self.queryPacket)))
        XCTAssertTrue(IPv4UDPPacket.hasValidIPv4Checksum([UInt8](Self.expectedReply)))
        XCTAssertTrue(IPv4UDPPacket.hasValidUDPChecksum([UInt8](Self.expectedReply)))
    }

    func testCorruptHeaderChecksumIsDetected() {
        var bytes = [UInt8](Self.queryPacket)
        bytes[10] ^= 0xFF
        XCTAssertFalse(IPv4UDPPacket.hasValidIPv4Checksum(bytes))
    }

    func testRoundTripThroughBuildAndParse() throws {
        let packet = UDPPacket(
            sourceAddress: [127, 0, 0, 1],
            destinationAddress: [198, 18, 0, 2],
            sourcePort: 5353,
            destinationPort: 53,
            payload: [1, 2, 3, 4, 5]
        )
        let bytes = IPv4UDPPacket.build(packet)
        let parsed = try XCTUnwrap(IPv4UDPPacket.parse(bytes))
        XCTAssertEqual(parsed, packet)
        XCTAssertTrue(IPv4UDPPacket.hasValidIPv4Checksum(bytes))
        XCTAssertTrue(IPv4UDPPacket.hasValidUDPChecksum(bytes))
    }

    func testOddLengthPayloadChecksum() throws {
        let packet = UDPPacket(
            sourceAddress: [198, 18, 0, 1],
            destinationAddress: [10, 0, 0, 1],
            sourcePort: 53,
            destinationPort: 4444,
            payload: [9, 8, 7]
        )
        let bytes = IPv4UDPPacket.build(packet)
        XCTAssertTrue(IPv4UDPPacket.hasValidIPv4Checksum(bytes))
        XCTAssertTrue(IPv4UDPPacket.hasValidUDPChecksum(bytes))
    }

    func testRejectsNonUDP() throws {
        var bytes = [UInt8](Self.queryPacket)
        bytes[9] = 6 // TCP
        XCTAssertNil(IPv4UDPPacket.parse(bytes))
    }

    func testRejectsIPv6AndTruncatedPackets() {
        var ipv6 = [UInt8](Self.queryPacket)
        ipv6[0] = 0x60
        XCTAssertNil(IPv4UDPPacket.parse(ipv6))

        XCTAssertNil(IPv4UDPPacket.parse([]))
        XCTAssertNil(IPv4UDPPacket.parse(Array([UInt8](Self.queryPacket).prefix(19))))
        // Total length larger than the buffer.
        var badLength = [UInt8](Self.queryPacket)
        badLength[3] = 0xFF
        XCTAssertNil(IPv4UDPPacket.parse(badLength))
        // UDP length beyond the IP total length.
        var badUDP = [UInt8](Self.queryPacket)
        badUDP[24] = 0xFF
        XCTAssertNil(IPv4UDPPacket.parse(badUDP))
    }

    func testRejectsFragments() {
        var moreFragments = [UInt8](Self.queryPacket)
        moreFragments[6] |= 0x20 // MF flag
        XCTAssertNil(IPv4UDPPacket.parse(moreFragments))

        var fragmentOffset = [UInt8](Self.queryPacket)
        fragmentOffset[7] = 0x10 // non-zero fragment offset
        XCTAssertNil(IPv4UDPPacket.parse(fragmentOffset))
    }

    func testAcceptsZeroUDPChecksumFromPeer() throws {
        var bytes = [UInt8](Self.queryPacket)
        bytes[26] = 0
        bytes[27] = 0
        XCTAssertTrue(IPv4UDPPacket.hasValidUDPChecksum(bytes))
        XCTAssertNotNil(IPv4UDPPacket.parse(bytes))
    }
}
