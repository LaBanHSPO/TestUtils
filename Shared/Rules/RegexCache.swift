import Foundation

/// Compiled user regexes, keyed by pattern. Rules are evaluated on every
/// decrypted request, so compiling per evaluation would cost a parse per rule
/// per request; the proxy clears this cache whenever the rules are reloaded.
///
/// Invalid patterns are cached as `nil` so they are not re-parsed either; the
/// rule engine treats them as a non-match. `NSRegularExpression` is immutable
/// and safe to share across threads once built.
public final class RegexCache {
    public static let shared = RegexCache()

    /// Bounds memory if patterns churn without a reload (each distinct pattern
    /// is one entry; a rule set is far smaller than this).
    private let maxEntries: Int
    private let lock = NSLock()
    private var entries: [String: NSRegularExpression?] = [:]

    public init(maxEntries: Int = 512) {
        self.maxEntries = maxEntries
    }

    /// The compiled expression, or nil when the pattern does not compile.
    public func expression(for pattern: String) -> NSRegularExpression? {
        lock.lock()
        if let cached = entries[pattern] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let compiled = try? NSRegularExpression(pattern: pattern)

        lock.lock()
        if entries.count >= maxEntries {
            entries.removeAll(keepingCapacity: true)
        }
        entries[pattern] = .some(compiled)
        lock.unlock()
        return compiled
    }

    public func removeAll() {
        lock.lock()
        entries.removeAll()
        lock.unlock()
    }

    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }
}
