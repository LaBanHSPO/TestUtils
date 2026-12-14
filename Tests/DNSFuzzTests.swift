import XCTest
import TestKitShared
import TunnelCore

/// Malformed-input fuzzing: whatever arrives, parsing and deciding must return
/// nil/`.drop` instead of crashing. Deterministic and looped 10k times.
final class DNSFuzzTests: XCTestCase {
    private let fixtures: [Data] = [
        DNSMessageParsingTests.queryAWithOPT,
        DNSMessageParsingTests.queryHTTPS,
        DNSMessageParsingTests.pointerLoop,
        IPv4UDPPacketTests.queryPacket,
        DNSMessageBuilderTests.expectedAResponse,
        TestSupport.query(name: "a.b.c.example.com", type: DNSTypeNumber.aaaa, opt: true)
    ]

    private let table = MatchTable(entries: [
        HostEntry(hostname: "api.example.com", ipv4: "10.0.0.7"),
        HostEntry(hostname: "*.example.com", ipv4: "10.0.0.8")
    ])

    func testTruncationsNeverCrash() {
        for fixture in fixtures {
            for length in 0...fixture.count {
                let candidate = Data(fixture.prefix(length))
                _ = DNSMessage.parse(candidate)
                _ = DNSResolverLogic.decide(rawPacket: candidate, table: table)
                _ = IPv4UDPPacket.parse([UInt8](candidate))
            }
        }
    }

    func testRandomMutationsNeverCrash() {
        var rng = TestSupport.SplitMix64(seed: 0xC0FFEE)
        for _ in 0..<10_000 {
            let fixture = fixtures[Int(rng.next() % UInt64(fixtures.count))]
            var bytes = [UInt8](fixture)

            // Truncate at a random point, then flip a few random bytes.
            let truncateAt = Int(rng.next() % UInt64(bytes.count + 1))
            bytes = Array(bytes.prefix(truncateAt))
            let flips = Int(rng.next() % 4)
            for _ in 0..<flips where !bytes.isEmpty {
                let index = Int(rng.next() % UInt64(bytes.count))
                bytes[index] ^= UInt8(truncatingIfNeeded: rng.next())
            }

            let candidate = Data(bytes)
            if let message = DNSMessage.parse(candidate) {
                if let decision = DNSResolverLogic.decide(message, table: table) as DNSPacketDecision? {
                    if case .answer(let response) = decision {
                        // Any answer we build must itself parse.
                        XCTAssertNotNil(DNSMessage.parse(response))
                    }
                }
            }
            _ = IPv4UDPPacket.parse(bytes)
        }
    }

    func testRandomBytesNeverCrash() {
        var rng = TestSupport.SplitMix64(seed: 42)
        for _ in 0..<10_000 {
            let count = Int(rng.next() % 600)
            var bytes: [UInt8] = []
            bytes.reserveCapacity(count)
            for _ in 0..<count {
                bytes.append(UInt8(truncatingIfNeeded: rng.next()))
            }
            _ = DNSMessage.parse(Data(bytes))
            _ = IPv4UDPPacket.parse(bytes)
        }
    }
}
