import Foundation

/// What happened to one DNS query.
public enum QueryLogOutcome: String, Codable, Equatable, Sendable, CaseIterable {
    case mapped
    case forwarded
    case dropped
    case failed
}

/// One row of the 200-entry DNS query log. Lives in Shared so the app can read
/// `query-log.json` without linking the tunnel core.
public struct QueryLogEntry: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var time: Date
    public var domain: String
    /// Record type name, e.g. "A", "AAAA", "HTTPS", "TYPE99".
    public var type: String
    public var outcome: QueryLogOutcome
    /// Mapped IP, upstream target, or the drop/failure reason.
    public var detail: String?

    public init(
        id: UUID = UUID(),
        time: Date = Date(),
        domain: String,
        type: String,
        outcome: QueryLogOutcome,
        detail: String? = nil
    ) {
        self.id = id
        self.time = time
        self.domain = domain
        self.type = type
        self.outcome = outcome
        self.detail = detail
    }
}

/// DNS record type numbers used by the tunnel.
public enum DNSTypeNumber {
    public static let a: UInt16 = 1
    public static let ns: UInt16 = 2
    public static let cname: UInt16 = 5
    public static let soa: UInt16 = 6
    public static let ptr: UInt16 = 12
    public static let mx: UInt16 = 15
    public static let txt: UInt16 = 16
    public static let aaaa: UInt16 = 28
    public static let srv: UInt16 = 33
    public static let opt: UInt16 = 41
    public static let svcb: UInt16 = 64
    public static let https: UInt16 = 65
    public static let any: UInt16 = 255

    public static func name(for type: UInt16) -> String {
        switch type {
        case a: return "A"
        case ns: return "NS"
        case cname: return "CNAME"
        case soa: return "SOA"
        case ptr: return "PTR"
        case mx: return "MX"
        case txt: return "TXT"
        case aaaa: return "AAAA"
        case srv: return "SRV"
        case opt: return "OPT"
        case svcb: return "SVCB"
        case https: return "HTTPS"
        case any: return "ANY"
        default: return "TYPE\(type)"
        }
    }
}
