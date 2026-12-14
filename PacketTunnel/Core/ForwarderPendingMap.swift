import Foundation

/// Key for one in-flight upstream DNS query: the client port plus the DNS
/// transaction id (rule 4 of the brief: "match by transaction id + client port").
public struct ForwarderKey: Hashable, Sendable {
    public let clientPort: UInt16
    public let transactionID: UInt16

    public init(clientPort: UInt16, transactionID: UInt16) {
        self.clientPort = clientPort
        self.transactionID = transactionID
    }
}

/// Bounded map of in-flight upstream queries, extracted from the extension so
/// the lifetime rules are unit-testable.
///
/// - A duplicate key replaces the older entry (same client port + txid).
/// - A new key is rejected when the map is full, so the caller drops the query.
/// - `pruneExpired` returns the keys that exceeded the timeout, oldest first.
public struct ForwarderPendingMap<Value> {
    public struct Entry {
        public let value: Value
        public let insertedAt: Date

        public init(value: Value, insertedAt: Date) {
            self.value = value
            self.insertedAt = insertedAt
        }
    }

    public let capacity: Int
    private var entries: [ForwarderKey: Entry]
    private var order: [ForwarderKey]

    public init(capacity: Int) {
        self.capacity = max(1, capacity)
        self.entries = [:]
        self.order = []
    }

    public var count: Int { entries.count }
    public var isFull: Bool { entries.count >= capacity }

    /// Keys in insertion order (deterministic for logging and tests).
    public var keys: [ForwarderKey] {
        order.filter { entries[$0] != nil }
    }

    /// - Returns: false when the map is full and the key is new. Duplicates
    ///   always replace and keep their original queue position.
    @discardableResult
    public mutating func insert(_ value: Value, for key: ForwarderKey, at date: Date) -> Bool {
        if entries[key] != nil {
            entries[key] = Entry(value: value, insertedAt: date)
            return true
        }
        guard entries.count < capacity else { return false }
        entries[key] = Entry(value: value, insertedAt: date)
        order.append(key)
        return true
    }

    public func value(for key: ForwarderKey) -> Value? {
        entries[key]?.value
    }

    public func insertedAt(_ key: ForwarderKey) -> Date? {
        entries[key]?.insertedAt
    }

    @discardableResult
    public mutating func remove(_ key: ForwarderKey) -> Value? {
        guard let entry = entries.removeValue(forKey: key) else { return nil }
        if let index = order.firstIndex(of: key) {
            order.remove(at: index)
        }
        return entry.value
    }

    public mutating func removeAll() {
        entries.removeAll()
        order.removeAll()
    }

    /// Removes and returns keys older than `timeout`, oldest first.
    @discardableResult
    public mutating func pruneExpired(now: Date, timeout: TimeInterval) -> [ForwarderKey] {
        var expired: [ForwarderKey] = []
        for key in order {
            guard let entry = entries[key] else { continue }
            if now.timeIntervalSince(entry.insertedAt) >= timeout {
                expired.append(key)
            }
        }
        for key in expired {
            _ = remove(key)
        }
        return expired
    }
}
