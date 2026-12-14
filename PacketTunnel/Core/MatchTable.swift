import Foundation
import TestKitShared

/// The match table for one active profile.
///
/// `lookup` gives exact matches first, then the longest wildcard suffix. A
/// wildcard never matches its apex, so `*.example.com` does not answer for
/// `example.com` (the apex must be added as its own entry). `matchDomains` is
/// the deduplicated list of DNS suffixes handed to `NEDNSSettings`; it may be
/// empty and the caller enforces the "never start with an empty list" rule.
public struct MatchTable {
    public let matchDomains: [String]
    private let exact: [String: HostEntry]
    private let wildcards: [(suffix: String, entry: HostEntry)]
    private let entriesByID: [UUID: HostEntry]

    public init(entries: [HostEntry]) {
        var exactMap: [String: HostEntry] = [:]
        var wildcardList: [(suffix: String, entry: HostEntry)] = []
        var suffixes = Set<String>()
        var byID: [UUID: HostEntry] = [:]

        for entry in entries where entry.enabled && entry.hasAnyAddress {
            guard let normalized = HostnameNormalizer.normalizeOrNil(entry.hostname) else { continue }
            var stored = entry
            stored.hostname = normalized
            byID[entry.id] = stored

            if stored.isWildcard {
                let suffix = HostnameNormalizer.dnsSuffix(of: normalized)
                // A wildcard for a single label ("*.com") would capture a TLD;
                // HostnameNormalizer already requires two labels after the star.
                wildcardList.append((suffix: suffix, entry: stored))
                suffixes.insert(suffix)
            } else {
                exactMap[normalized] = stored
                suffixes.insert(normalized)
            }
        }

        wildcardList.sort { lhs, rhs in
            if lhs.suffix.count != rhs.suffix.count { return lhs.suffix.count > rhs.suffix.count }
            return lhs.suffix < rhs.suffix
        }

        self.exact = exactMap
        self.wildcards = wildcardList
        self.matchDomains = suffixes.sorted()
        self.entriesByID = byID
    }

    public var isEmpty: Bool { matchDomains.isEmpty }

    /// Exact match first, then the longest wildcard suffix (subdomains only).
    public func lookup(_ name: String) -> HostEntry? {
        guard let normalized = HostnameNormalizer.normalizeOrNil(name) else { return nil }
        if let match = exact[normalized] { return match }
        for wildcard in wildcards where normalized.hasSuffix("." + wildcard.suffix) {
            return wildcard.entry
        }
        return nil
    }

    public func entry(id: UUID) -> HostEntry? {
        entriesByID[id]
    }

    /// All entries that participate in matching, for diagnostics.
    public var allEntries: [HostEntry] {
        Array(entriesByID.values).sorted { $0.hostname < $1.hostname }
    }
}
