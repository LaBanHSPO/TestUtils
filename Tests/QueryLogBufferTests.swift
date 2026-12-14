import XCTest
import TestKitShared
import TunnelCore

final class QueryLogBufferTests: XCTestCase {
    private func entry(_ index: Int) -> QueryLogEntry {
        QueryLogEntry(domain: "q\(index).example.com", type: "A", outcome: .mapped)
    }

    func testAppendAndSnapshotOrder() {
        var buffer = QueryLogBuffer(capacity: 3)
        buffer.append(entry(1))
        buffer.append(entry(2))
        XCTAssertEqual(buffer.snapshot().map(\.domain), ["q1.example.com", "q2.example.com"])
        XCTAssertEqual(buffer.snapshotNewestFirst().map(\.domain), ["q2.example.com", "q1.example.com"])
    }

    func testOverflowKeepsNewestCapacity() {
        var buffer = QueryLogBuffer(capacity: 200)
        for index in 0..<250 {
            buffer.append(entry(index))
        }
        let snapshot = buffer.snapshot()
        XCTAssertEqual(snapshot.count, 200)
        XCTAssertEqual(snapshot.first?.domain, "q50.example.com")
        XCTAssertEqual(snapshot.last?.domain, "q249.example.com")
        XCTAssertEqual(buffer.snapshotNewestFirst().first?.domain, "q249.example.com")
    }

    func testSmallCapacityWrapsCorrectly() {
        var buffer = QueryLogBuffer(capacity: 2)
        for index in 0..<5 {
            buffer.append(entry(index))
        }
        XCTAssertEqual(buffer.snapshot().map(\.domain), ["q3.example.com", "q4.example.com"])
    }

    func testRemoveAll() {
        var buffer = QueryLogBuffer(capacity: 10)
        buffer.append(entry(0))
        buffer.removeAll()
        XCTAssertTrue(buffer.isEmpty)
        XCTAssertTrue(buffer.snapshot().isEmpty)
        buffer.append(entry(1))
        XCTAssertEqual(buffer.snapshot().count, 1)
    }

    func testCodableRoundTrip() throws {
        let entries = [entry(1), entry(2)]
        let data = try JSONEncoder().encode(entries)
        let decoded = try JSONDecoder().decode([QueryLogEntry].self, from: data)
        XCTAssertEqual(decoded, entries)
    }

    func testCapacityIsAtLeastOne() {
        var buffer = QueryLogBuffer(capacity: 0)
        XCTAssertEqual(buffer.capacity, 1)
        buffer.append(entry(1))
        buffer.append(entry(2))
        XCTAssertEqual(buffer.snapshot().map(\.domain), ["q2.example.com"])
    }
}
