import XCTest
@testable import TestKitShared

final class HostsFileCodecTests: XCTestCase {
    private let sample = """
    # TestKit sample hosts file

    171.244.51.115 stag-mm-oms.viettelpost.vn   # staging OMS
    10.0.0.7 api.example.com www-api.example.com
    2001:db8::1 api.example.com
    10.0.0.8 legacy.example.com
    not-an-ip broken.example.com
    10.0.0.9
    10.0.0.10 bad..name.example.com
    10.0.0.11 dup.example.com
    10.0.0.12 dup.example.com
    """

    func testParsesHostsFormat() {
        let result = HostsFileCodec.parse(sample)
        XCTAssertEqual(result.entries.map(\.hostname), [
            "stag-mm-oms.viettelpost.vn",
            "api.example.com",
            "www-api.example.com",
            "legacy.example.com",
            "dup.example.com"
        ])
        XCTAssertEqual(result.entries[1].ipv4, "10.0.0.7")
        XCTAssertEqual(result.entries[1].ipv6, "2001:db8::1")
        XCTAssertEqual(result.entries[0].note, "")
    }

    func testMergesIPv4AndIPv6Lines() {
        let result = HostsFileCodec.parse("""
        10.0.0.7 api.example.com
        2001:db8::1 api.example.com
        """)
        XCTAssertEqual(result.entries.count, 1)
        XCTAssertEqual(result.entries[0].ipv4, "10.0.0.7")
        XCTAssertEqual(result.entries[0].ipv6, "2001:db8::1")
    }

    func testIPv6OnlyLineCreatesEntryWithoutIPv4() {
        let result = HostsFileCodec.parse("2001:db8::5 v6.example.com")
        XCTAssertEqual(result.entries.count, 1)
        XCTAssertEqual(result.entries[0].ipv4, "")
        XCTAssertNil(result.entries[0].ipv4OrNil)
        XCTAssertEqual(result.entries[0].ipv6, "2001:db8::5")
    }

    func testDuplicateOnTheSameFamilyIsReportedWithLineNumber() {
        let result = HostsFileCodec.parse("""
        10.0.0.1 dup.example.com
        10.0.0.2 dup.example.com
        """)
        XCTAssertEqual(result.entries.count, 1)
        XCTAssertEqual(result.entries[0].ipv4, "10.0.0.1")
        XCTAssertEqual(result.skipped.count, 1)
        XCTAssertEqual(result.skipped[0].lineNumber, 2)
        XCTAssertEqual(result.skipped[0].reason, .duplicateHostname("dup.example.com"))
    }

    func testReportsSkippedLinesWithNumbers() {
        let result = HostsFileCodec.parse(sample)
        let reasons = result.skipped.map { ($0.lineNumber, $0.reason) }
        XCTAssertTrue(reasons.contains(where: { $0.0 == 7 && $0.1 == .invalidAddress("not-an-ip") }))
        XCTAssertTrue(reasons.contains(where: { $0.0 == 8 && $0.1 == .missingHostname }))
        XCTAssertTrue(reasons.contains(where: { $0.0 == 9 && $0.1 == .invalidHostname("bad..name.example.com") }))
        XCTAssertTrue(reasons.contains(where: { $0.0 == 11 && $0.1 == .duplicateHostname("dup.example.com") }))
    }

    func testBlankAndCommentLinesAreNotReported() {
        let result = HostsFileCodec.parse("""
        # comment

           # indented comment
        10.0.0.1 a.example.com
        """)
        XCTAssertEqual(result.entries.count, 1)
        XCTAssertTrue(result.skipped.isEmpty)
    }

    func testInlineCommentAndTabs() {
        let result = HostsFileCodec.parse("10.0.0.1\ta.example.com b.example.com # trailing")
        XCTAssertEqual(result.entries.map(\.hostname), ["a.example.com", "b.example.com"])
    }

    func testHostnameIsNormalizedOnImport() {
        let result = HostsFileCodec.parse("10.0.0.1 API.Example.COM.")
        XCTAssertEqual(result.entries.first?.hostname, "api.example.com")
    }

    func testPunycodeImport() {
        let result = HostsFileCodec.parse("10.0.0.1 bücher.de")
        XCTAssertEqual(result.entries.first?.hostname, "xn--bcher-kva.de")
    }

    func testExportRoundTrip() {
        let entries = [
            HostEntry(hostname: "api.example.com", ipv4: "10.0.0.7", ipv6: "2001:db8::1", note: "test api"),
            HostEntry(hostname: "*.wild.example.com", ipv4: "10.0.0.8")
        ]
        let text = HostsFileCodec.export(entries)
        XCTAssertTrue(text.contains("# test api"))
        XCTAssertTrue(text.contains("10.0.0.7 api.example.com"))
        XCTAssertTrue(text.contains("2001:db8::1 api.example.com"))
        XCTAssertTrue(text.contains("10.0.0.8 *.wild.example.com"))

        let parsed = HostsFileCodec.parse(text)
        XCTAssertEqual(parsed.entries.count, 2)
        XCTAssertEqual(parsed.entries[0].ipv4, "10.0.0.7")
        XCTAssertEqual(parsed.entries[0].ipv6, "2001:db8::1")
        XCTAssertEqual(parsed.entries[1].hostname, "*.wild.example.com")
    }

    func testEmptyInput() {
        let result = HostsFileCodec.parse("")
        XCTAssertTrue(result.entries.isEmpty)
        XCTAssertTrue(result.skipped.isEmpty)
    }
}
