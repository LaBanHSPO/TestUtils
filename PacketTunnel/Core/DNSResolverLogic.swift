import Foundation
import TestKitShared

/// What the tunnel does with one DNS query.
public enum DNSPacketDecision: Equatable {
    /// Send these bytes back to the client.
    case answer(Data)
    /// Forward the original query to the upstream resolver.
    case forward
    /// Drop silently (malformed, non-query, or a response packet).
    case drop
}

/// The pure decision for rule 4 of the brief.
///
/// Mapped host: A -> mapped IPv4, AAAA -> mapped IPv6 (or empty NOERROR when
/// none is configured), every other type (HTTPS/SVCB and so on) -> empty
/// NOERROR. Not mapped: forward unchanged. A query carrying more than one
/// question is answered with FORMERR (documented choice; the alternative was
/// "answer the first"). Non-QUERY opcodes and response packets are dropped.
public enum DNSResolverLogic {
    public static func decide(_ query: DNSMessage, table: MatchTable) -> DNSPacketDecision {
        if query.isResponse { return .drop }
        guard query.opcode == 0 else { return .drop }

        guard query.questions.count == 1 else {
            // 0 questions is malformed, >1 questions is a documented FORMERR.
            return .answer(query.formErrResponse())
        }
        let question = query.questions[0]
        guard question.qclass == 1 else { return .forward }
        guard let entry = table.lookup(question.name) else { return .forward }

        switch question.type {
        case DNSTypeNumber.a:
            return .answer(query.answered(ipv4: entry.ipv4OrNil, ipv6: nil))
        case DNSTypeNumber.aaaa:
            return .answer(query.answered(ipv4: nil, ipv6: entry.ipv6OrNil))
        default:
            // Type 65 (HTTPS/SVCB) must never be forwarded for a mapped host:
            // the real answer would leak the real IP through ipv4hint.
            return .answer(query.emptyNoErrorResponse())
        }
    }

    /// Parses first, then decides. Malformed input is dropped, never fatal.
    public static func decide(rawPacket: Data, table: MatchTable) -> DNSPacketDecision {
        guard let query = DNSMessage.parse(rawPacket) else { return .drop }
        return decide(query, table: table)
    }
}
