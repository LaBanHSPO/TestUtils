import Darwin
import Foundation

/// IPv4 / IPv6 validation built on `inet_pton` (no string splitting heuristics).
public enum IPValidator {
    public static func isValidIPv4(_ string: String) -> Bool {
        ipv4Bytes(string) != nil
    }

    public static func isValidIPv6(_ string: String) -> Bool {
        ipv6Bytes(string) != nil
    }

    public static func isValidAddress(_ string: String) -> Bool {
        isValidIPv4(string) || isValidIPv6(string)
    }

    public static func ipv4Bytes(_ string: String) -> [UInt8]? {
        var address = in_addr()
        guard string.withCString({ inet_pton(AF_INET, $0, &address) }) == 1 else { return nil }
        return withUnsafeBytes(of: &address) { Array($0) }
    }

    public static func ipv6Bytes(_ string: String) -> [UInt8]? {
        // Zone identifiers ("fe80::1%en0") are not valid in a DNS answer.
        guard !string.contains("%") else { return nil }
        var address = in6_addr()
        guard string.withCString({ inet_pton(AF_INET6, $0, &address) }) == 1 else { return nil }
        return withUnsafeBytes(of: &address) { Array($0) }
    }

    /// The IPv4 address carried by an IPv4-mapped IPv6 address
    /// (`::ffff:a.b.c.d`), so range checks cannot be bypassed by writing an
    /// IPv4 address in IPv6 form.
    static func ipv4OrMappedBytes(_ string: String) -> [UInt8]? {
        if let bytes = ipv4Bytes(string) { return bytes }
        guard let bytes = ipv6Bytes(string),
              bytes.prefix(10).allSatisfy({ $0 == 0 }),
              bytes[10] == 0xFF, bytes[11] == 0xFF else { return nil }
        return Array(bytes[12..<16])
    }

    /// `127.0.0.0/8` or `::1` (also `::ffff:127.x.x.x`).
    public static func isLoopback(_ string: String) -> Bool {
        if let bytes = ipv4OrMappedBytes(string) {
            return bytes[0] == 127
        }
        if let bytes = ipv6Bytes(string) {
            let loopback = [UInt8](repeating: 0, count: 15) + [1]
            return bytes == loopback
        }
        return false
    }

    /// `198.18.0.0/15`, the benchmark range reserved for the tunnel's virtual
    /// DNS server. An upstream DNS inside it would loop back into the tunnel.
    public static func isInTunnelReservedRange(_ string: String) -> Bool {
        guard let bytes = ipv4OrMappedBytes(string) else { return false }
        return bytes[0] == 198 && (bytes[1] == 18 || bytes[1] == 19)
    }

    /// `0.0.0.0` / `::` (unspecified).
    public static func isUnspecified(_ string: String) -> Bool {
        if let bytes = ipv4OrMappedBytes(string) {
            return bytes.allSatisfy { $0 == 0 }
        }
        if let bytes = ipv6Bytes(string) {
            return bytes.allSatisfy { $0 == 0 }
        }
        return false
    }

    /// Validation used by Settings for the upstream DNS server.
    public static func isValidUpstreamDNS(_ string: String) -> Bool {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidAddress(trimmed) else { return false }
        if isLoopback(trimmed) { return false }
        if isInTunnelReservedRange(trimmed) { return false }
        if isUnspecified(trimmed) { return false }
        return true
    }
}
