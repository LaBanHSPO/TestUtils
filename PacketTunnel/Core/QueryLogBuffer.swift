import Foundation
import TestKitShared

/// Fixed-capacity ring buffer for the DNS query log.
///
/// Appending when full overwrites the oldest entry, so the newest `capacity`
/// entries are always kept. The extension flushes `snapshot()` in debounced
/// batches; nothing here touches disk.
public struct QueryLogBuffer {
    public let capacity: Int
    private var storage: [QueryLogEntry?]
    private var head: Int = 0
    private var count: Int = 0

    public init(capacity: Int = TestKitConstants.queryLogCapacity) {
        self.capacity = max(1, capacity)
        self.storage = Array(repeating: nil, count: self.capacity)
    }

    public var isEmpty: Bool { count == 0 }
    public var isFull: Bool { count == capacity }

    public mutating func append(_ entry: QueryLogEntry) {
        if count < capacity {
            storage[(head + count) % capacity] = entry
            count += 1
        } else {
            storage[head] = entry
            head = (head + 1) % capacity
        }
    }

    /// Entries ordered oldest first.
    public func snapshot() -> [QueryLogEntry] {
        var result: [QueryLogEntry] = []
        result.reserveCapacity(count)
        for offset in 0..<count {
            if let entry = storage[(head + offset) % capacity] {
                result.append(entry)
            }
        }
        return result
    }

    /// Entries ordered newest first, for the UI.
    public func snapshotNewestFirst() -> [QueryLogEntry] {
        snapshot().reversed()
    }

    public mutating func removeAll() {
        storage = Array(repeating: nil, count: capacity)
        head = 0
        count = 0
    }
}
