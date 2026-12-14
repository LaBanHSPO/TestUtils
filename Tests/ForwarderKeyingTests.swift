import XCTest
import TestKitShared
import TunnelCore

/// The forwarding rules that are easy to get wrong live in `ForwarderPendingMap`,
/// so they are tested here instead of through NetworkExtension.
final class ForwarderKeyingTests: XCTestCase {
    private let keyA = ForwarderKey(clientPort: 5353, transactionID: 0x1234)
    private let keyB = ForwarderKey(clientPort: 5353, transactionID: 0x1235)
    private let keyC = ForwarderKey(clientPort: 5354, transactionID: 0x1234)

    func testInsertAndLookup() {
        var map = ForwarderPendingMap<String>(capacity: 64)
        XCTAssertTrue(map.insert("a", for: keyA, at: Date()))
        XCTAssertEqual(map.value(for: keyA), "a")
        XCTAssertNil(map.value(for: keyB))
        XCTAssertEqual(map.count, 1)
    }

    func testSamePortDifferentTransactionIDAreDistinct() {
        var map = ForwarderPendingMap<String>(capacity: 64)
        XCTAssertTrue(map.insert("a", for: keyA, at: Date()))
        XCTAssertTrue(map.insert("b", for: keyB, at: Date()))
        XCTAssertTrue(map.insert("c", for: keyC, at: Date()))
        XCTAssertEqual(map.count, 3)
        XCTAssertEqual(map.value(for: keyA), "a")
        XCTAssertEqual(map.value(for: keyB), "b")
        XCTAssertEqual(map.value(for: keyC), "c")
    }

    func testDuplicateKeyReplacesOlderEntry() {
        var map = ForwarderPendingMap<String>(capacity: 64)
        let start = Date()
        XCTAssertTrue(map.insert("old", for: keyA, at: start))
        XCTAssertTrue(map.insert("new", for: keyA, at: start.addingTimeInterval(1)))
        XCTAssertEqual(map.count, 1)
        XCTAssertEqual(map.value(for: keyA), "new")
        XCTAssertEqual(map.insertedAt(keyA), start.addingTimeInterval(1))
        XCTAssertEqual(map.keys, [keyA])
    }

    func testCapDropsNewKeysButStillReplacesDuplicates() {
        var map = ForwarderPendingMap<String>(capacity: 2)
        XCTAssertTrue(map.insert("a", for: keyA, at: Date()))
        XCTAssertTrue(map.insert("b", for: keyB, at: Date()))
        XCTAssertTrue(map.isFull)

        XCTAssertFalse(map.insert("c", for: keyC, at: Date()))
        XCTAssertEqual(map.count, 2)
        XCTAssertNil(map.value(for: keyC))

        // A duplicate of an existing key is allowed even when full.
        XCTAssertTrue(map.insert("a2", for: keyA, at: Date()))
        XCTAssertEqual(map.value(for: keyA), "a2")
        XCTAssertEqual(map.count, 2)
    }

    func testPruneExpiredReturnsOldestFirstAndRemoves() {
        var map = ForwarderPendingMap<String>(capacity: 64)
        let start = Date()
        XCTAssertTrue(map.insert("a", for: keyA, at: start))
        XCTAssertTrue(map.insert("b", for: keyB, at: start.addingTimeInterval(1)))
        XCTAssertTrue(map.insert("c", for: keyC, at: start.addingTimeInterval(2.5)))

        let now = start.addingTimeInterval(3)
        let expired = map.pruneExpired(now: now, timeout: 2)
        XCTAssertEqual(expired, [keyA, keyB])
        XCTAssertEqual(map.count, 1)
        XCTAssertEqual(map.value(for: keyC), "c")

        // Exactly at the timeout boundary counts as expired.
        XCTAssertEqual(map.pruneExpired(now: start.addingTimeInterval(4.5), timeout: 2), [keyC])
        XCTAssertTrue(map.keys.isEmpty)
    }

    func testRemoveAndRemoveAll() {
        var map = ForwarderPendingMap<Int>(capacity: 4)
        map.insert(1, for: keyA, at: Date())
        map.insert(2, for: keyB, at: Date())
        XCTAssertEqual(map.remove(keyA), 1)
        XCTAssertNil(map.remove(keyA))
        XCTAssertEqual(map.keys, [keyB])
        map.removeAll()
        XCTAssertEqual(map.count, 0)
        XCTAssertTrue(map.keys.isEmpty)
    }

    func testKeysStayInInsertionOrderAfterRemoval() {
        var map = ForwarderPendingMap<Int>(capacity: 4)
        map.insert(1, for: keyA, at: Date())
        map.insert(2, for: keyB, at: Date())
        map.insert(3, for: keyC, at: Date())
        map.remove(keyB)
        XCTAssertEqual(map.keys, [keyA, keyC])
    }

    func testCapacityHasMinimumOfOne() {
        var map = ForwarderPendingMap<Int>(capacity: 0)
        XCTAssertEqual(map.capacity, 1)
        XCTAssertTrue(map.insert(1, for: keyA, at: Date()))
        XCTAssertFalse(map.insert(2, for: keyB, at: Date()))
    }
}
