import XCTest
@testable import TestKitShared

final class IPValidatorTests: XCTestCase {
    func testIPv4() {
        XCTAssertTrue(IPValidator.isValidIPv4("171.244.51.115"))
        XCTAssertTrue(IPValidator.isValidIPv4("0.0.0.0"))
        XCTAssertFalse(IPValidator.isValidIPv4("256.1.1.1"))
        XCTAssertFalse(IPValidator.isValidIPv4("1.2.3"))
        XCTAssertFalse(IPValidator.isValidIPv4("1.2.3.4.5"))
        XCTAssertFalse(IPValidator.isValidIPv4("::1"))
        XCTAssertFalse(IPValidator.isValidIPv4(""))
        XCTAssertTrue(IPValidator.isValidIPv4("198.18.0.1"))
    }

    func testIPv6() {
        XCTAssertTrue(IPValidator.isValidIPv6("2001:db8::1"))
        XCTAssertTrue(IPValidator.isValidIPv6("::1"))
        XCTAssertTrue(IPValidator.isValidIPv6("fe80::1%lo0") == false) // scope ids rejected by inet_pton
        XCTAssertFalse(IPValidator.isValidIPv6("1.2.3.4"))
        XCTAssertFalse(IPValidator.isValidIPv6("2001:db8:::1"))
    }

    func testLoopbackDetection() {
        XCTAssertTrue(IPValidator.isLoopback("127.0.0.1"))
        XCTAssertTrue(IPValidator.isLoopback("127.10.0.5"))
        XCTAssertTrue(IPValidator.isLoopback("::1"))
        XCTAssertFalse(IPValidator.isLoopback("1.1.1.1"))
        XCTAssertFalse(IPValidator.isLoopback("::2"))
    }

    func testTunnelReservedRange() {
        XCTAssertTrue(IPValidator.isInTunnelReservedRange("198.18.0.1"))
        XCTAssertTrue(IPValidator.isInTunnelReservedRange("198.19.255.255"))
        XCTAssertFalse(IPValidator.isInTunnelReservedRange("198.20.0.1"))
        XCTAssertFalse(IPValidator.isInTunnelReservedRange("1.1.1.1"))
        XCTAssertFalse(IPValidator.isInTunnelReservedRange("2001:db8::1"))
    }

    func testUpstreamValidation() {
        XCTAssertTrue(IPValidator.isValidUpstreamDNS("1.1.1.1"))
        XCTAssertTrue(IPValidator.isValidUpstreamDNS("8.8.8.8"))
        XCTAssertTrue(IPValidator.isValidUpstreamDNS("2001:4860:4860::8888"))
        XCTAssertFalse(IPValidator.isValidUpstreamDNS(""))
        XCTAssertFalse(IPValidator.isValidUpstreamDNS("not-an-ip"))
        // IPv4-mapped IPv6 must not bypass the loopback / tunnel-range checks.
        XCTAssertFalse(IPValidator.isValidUpstreamDNS("::ffff:127.0.0.1"))
        XCTAssertFalse(IPValidator.isValidUpstreamDNS("::ffff:198.18.0.1"))
        XCTAssertFalse(IPValidator.isValidUpstreamDNS("::ffff:0.0.0.0"))
        XCTAssertTrue(IPValidator.isValidUpstreamDNS("::ffff:1.1.1.1"))
        XCTAssertFalse(IPValidator.isValidUpstreamDNS("127.0.0.1"))
        XCTAssertFalse(IPValidator.isValidUpstreamDNS("::1"))
        XCTAssertFalse(IPValidator.isValidUpstreamDNS("198.18.0.53"))
        XCTAssertFalse(IPValidator.isValidUpstreamDNS("198.19.0.53"))
        XCTAssertFalse(IPValidator.isValidUpstreamDNS("0.0.0.0"))
    }

    func testByteConversion() {
        XCTAssertEqual(IPValidator.ipv4Bytes("10.1.2.3"), [10, 1, 2, 3])
        XCTAssertEqual(IPValidator.ipv4Bytes("171.244.51.115"), [171, 244, 51, 115])
        XCTAssertEqual(IPValidator.ipv6Bytes("::1"), [UInt8](repeating: 0, count: 15) + [1])
        XCTAssertNil(IPValidator.ipv4Bytes("nope"))
    }
}
