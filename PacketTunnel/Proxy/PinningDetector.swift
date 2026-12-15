import Foundation
import TestKitShared

/// Counts client-side TLS handshake failures on the decrypted (MITM) server
/// leg per host. An app that pins its certificates rejects the TestKit leaf:
/// the handshake ends with an alert (`unknown_ca`/`bad_certificate`) or the
/// client closes before it completes. After `threshold` failures inside
/// `window`, the host is reported once so the proxy can stop decrypting it.
public final class PinningDetector {
    private let threshold: Int
    private let window: TimeInterval
    private let now: () -> Date
    private let lock = NSLock()
    private var failures: [String: [Date]] = [:]
    /// Bounds memory if many distinct hosts fail without reaching the threshold.
    private let maxTrackedHosts = 1_000

    public init(
        threshold: Int = TestKitConstants.pinningFailureThreshold,
        window: TimeInterval = TestKitConstants.pinningFailureWindowSeconds,
        now: @escaping () -> Date = Date.init
    ) {
        self.threshold = max(1, threshold)
        self.window = window
        self.now = now
    }

    /// Records one failed handshake. Returns true exactly when this failure
    /// reaches the threshold; the host's history is then reset so it is not
    /// reported again for the same burst.
    @discardableResult
    public func recordFailure(host: String) -> Bool {
        let key = host.lowercased()
        let current = now()
        lock.lock()
        defer { lock.unlock() }
        var recent = (failures[key] ?? []).filter { current.timeIntervalSince($0) < window }
        recent.append(current)
        if recent.count >= threshold {
            failures[key] = nil
            return true
        }
        if failures[key] == nil, failures.count >= maxTrackedHosts {
            prune(before: current)
            if failures.count >= maxTrackedHosts {
                failures.removeAll()
            }
        }
        failures[key] = recent
        return false
    }

    /// A completed handshake proves the host accepts the TestKit leaf, so
    /// earlier failures were not pinning.
    public func recordSuccess(host: String) {
        lock.lock()
        failures[host.lowercased()] = nil
        lock.unlock()
    }

    public func failureCount(host: String) -> Int {
        let current = now()
        lock.lock()
        defer { lock.unlock() }
        return (failures[host.lowercased()] ?? []).filter { current.timeIntervalSince($0) < window }.count
    }

    private func prune(before current: Date) {
        failures = failures.compactMapValues { dates in
            let kept = dates.filter { current.timeIntervalSince($0) < window }
            return kept.isEmpty ? nil : kept
        }
    }
}
