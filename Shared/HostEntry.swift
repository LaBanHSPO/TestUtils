import Foundation

/// A single host mapping, like one line of `/etc/hosts`.
///
/// `hostname` is always the normalized form (lowercase, no trailing dot,
/// punycode for international names) and may be a wildcard (`*.example.com`).
/// `ipv4` is an empty string for IPv6-only entries, which are legal in a hosts
/// file; at least one of `ipv4` / `ipv6` must be non-empty.
public struct HostEntry: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: UUID
    public var hostname: String
    public var ipv4: String
    public var ipv6: String?
    public var enabled: Bool
    public var note: String

    public init(
        id: UUID = UUID(),
        hostname: String,
        ipv4: String,
        ipv6: String? = nil,
        enabled: Bool = true,
        note: String = ""
    ) {
        self.id = id
        self.hostname = hostname
        self.ipv4 = ipv4
        self.ipv6 = ipv6
        self.enabled = enabled
        self.note = note
    }

    /// True for `*.example.com` style entries.
    public var isWildcard: Bool {
        hostname.hasPrefix("*.")
    }

    /// The name without the leading `*.`, or the plain hostname.
    public var baseName: String {
        isWildcard ? String(hostname.dropFirst(2)) : hostname
    }

    public var hasIPv4: Bool { !ipv4.isEmpty }
    public var hasIPv6: Bool { !(ipv6 ?? "").isEmpty }
    public var hasAnyAddress: Bool { hasIPv4 || hasIPv6 }

    /// IPv6 as an optional value, treating the empty string as absent.
    public var ipv6OrNil: String? {
        guard let ipv6, !ipv6.isEmpty else { return nil }
        return ipv6
    }

    public var ipv4OrNil: String? { hasIPv4 ? ipv4 : nil }
}
