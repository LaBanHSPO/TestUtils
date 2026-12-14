import XCTest
import TestKitShared
import TunnelCore

final class MatchTableTests: XCTestCase {
    private func entry(
        _ hostname: String,
        _ ipv4: String = "10.0.0.1",
        enabled: Bool = true
    ) -> HostEntry {
        HostEntry(hostname: hostname, ipv4: ipv4, enabled: enabled)
    }

    func testExactMatch() {
        let table = MatchTable(entries: [entry("api.example.com", "10.0.0.7")])
        XCTAssertEqual(table.lookup("api.example.com")?.ipv4, "10.0.0.7")
        XCTAssertNil(table.lookup("x.api.example.com"))
        XCTAssertNil(table.lookup("example.com"))
    }

    func testLookupIsCaseInsensitiveAndIgnoresTrailingDot() {
        let table = MatchTable(entries: [entry("API.Example.com", "10.0.0.7")])
        XCTAssertEqual(table.lookup("api.example.COM.")?.ipv4, "10.0.0.7")
        XCTAssertEqual(table.lookup("API.EXAMPLE.COM")?.ipv4, "10.0.0.7")
        XCTAssertEqual(table.lookup("api.example.com.")?.ipv4, "10.0.0.7")
    }

    func testWildcardMatchesSubdomainsOnly() {
        let table = MatchTable(entries: [entry("*.example.com", "10.0.0.8")])
        XCTAssertEqual(table.lookup("a.example.com")?.ipv4, "10.0.0.8")
        XCTAssertEqual(table.lookup("a.b.example.com")?.ipv4, "10.0.0.8")
        XCTAssertNil(table.lookup("example.com"))
        XCTAssertNil(table.lookup("notexample.com"))
        XCTAssertNil(table.lookup("a.example.com.evil.test"))
    }

    func testLongestWildcardWins() {
        let table = MatchTable(entries: [
            entry("*.example.com", "10.0.0.8"),
            entry("*.api.example.com", "10.0.0.9")
        ])
        XCTAssertEqual(table.lookup("a.api.example.com")?.ipv4, "10.0.0.9")
        XCTAssertEqual(table.lookup("a.example.com")?.ipv4, "10.0.0.8")
    }

    func testExactBeatsWildcard() {
        let table = MatchTable(entries: [
            entry("*.example.com", "10.0.0.8"),
            entry("api.example.com", "10.0.0.9")
        ])
        XCTAssertEqual(table.lookup("api.example.com")?.ipv4, "10.0.0.9")
    }

    func testDisabledAndEmptyEntriesAreIgnored() {
        let disabled = entry("a.example.com", "10.0.0.1", enabled: false)
        let empty = HostEntry(hostname: "b.example.com", ipv4: "")
        let table = MatchTable(entries: [disabled, empty])
        XCTAssertTrue(table.matchDomains.isEmpty)
        XCTAssertNil(table.lookup("a.example.com"))
        XCTAssertNil(table.lookup("b.example.com"))
    }

    func testSuffixOnTheBorderIsForwarded() {
        // Rule 4 of the brief: only api.example.com is mapped, so a deeper name
        // must still be forwarded upstream, not answered.
        let table = MatchTable(entries: [entry("api.example.com", "10.0.0.7")])
        XCTAssertNil(table.lookup("x.api.example.com"))
        XCTAssertTrue(table.matchDomains.contains("api.example.com"))
    }

    func testMatchDomainsAreDeduplicatedSuffixes() {
        let table = MatchTable(entries: [
            entry("api.example.com", "10.0.0.1"),
            entry("API.example.com.", "10.0.0.2"),
            entry("*.wild.example.com", "10.0.0.3"),
            entry("*.example.com", "10.0.0.4"),
            entry("bücher.de", "10.0.0.5")
        ])
        XCTAssertEqual(
            table.matchDomains,
            ["api.example.com", "example.com", "wild.example.com", "xn--bcher-kva.de"]
        )
        XCTAssertFalse(table.matchDomains.contains("*.example.com"))
    }

    func testPunycodeEntryMatchesASCIIQuery() {
        let table = MatchTable(entries: [entry("bücher.de", "10.0.0.5")])
        XCTAssertEqual(table.lookup("xn--bcher-kva.de")?.ipv4, "10.0.0.5")
        XCTAssertEqual(table.lookup("XN--BCHER-KVA.DE.")?.ipv4, "10.0.0.5")
    }

    func testInvalidHostnamesAreSkipped() {
        let table = MatchTable(entries: [
            entry("bad..name", "10.0.0.1"),
            entry("good.example.com", "10.0.0.2")
        ])
        XCTAssertEqual(table.matchDomains, ["good.example.com"])
        XCTAssertEqual(table.allEntries.count, 1)
    }
}
