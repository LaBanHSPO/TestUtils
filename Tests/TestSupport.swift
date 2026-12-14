import Foundation
import XCTest

/// Small helpers shared by the test files.
enum TestSupport {
    static func data(hex: String) -> Data {
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else {
                fatalError("bad hex fixture")
            }
            bytes.append(byte)
            index = next
        }
        return Data(bytes)
    }

    static func uint16(_ data: Data, at offset: Int) -> UInt16 {
        let bytes = [UInt8](data)
        return UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
    }

    static func hexString(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    /// Builds a DNS query packet for tests (A/AAAA/HTTPS/anything).
    static func query(
        name: String,
        type: UInt16,
        id: UInt16 = 0x4242,
        rd: Bool = true,
        opt: Bool = false,
        extraQuestions: [String] = []
    ) -> Data {
        var bytes: [UInt8] = []
        bytes.append(UInt8(id >> 8))
        bytes.append(UInt8(id & 0xFF))
        let flags: UInt16 = rd ? 0x0100 : 0x0000
        bytes.append(UInt8(flags >> 8))
        bytes.append(UInt8(flags & 0xFF))
        let questionCount = UInt16(1 + extraQuestions.count)
        bytes.append(UInt8(questionCount >> 8))
        bytes.append(UInt8(questionCount & 0xFF))
        bytes.append(contentsOf: [0, 0, 0, 0]) // an, ns
        bytes.append(contentsOf: [0, opt ? 1 : 0])

        func appendName(_ host: String) {
            for label in host.split(separator: ".") {
                bytes.append(UInt8(label.utf8.count))
                bytes.append(contentsOf: Array(label.utf8))
            }
            bytes.append(0)
        }

        appendName(name)
        bytes.append(UInt8(type >> 8))
        bytes.append(UInt8(type & 0xFF))
        bytes.append(contentsOf: [0, 1]) // class IN

        for extra in extraQuestions {
            appendName(extra)
            bytes.append(UInt8(type >> 8))
            bytes.append(UInt8(type & 0xFF))
            bytes.append(contentsOf: [0, 1])
        }

        if opt {
            bytes.append(contentsOf: [0x00, 0x00, 0x29, 0x04, 0xD0, 0, 0, 0, 0, 0, 0])
        }
        return Data(bytes)
    }

    /// Deterministic RNG (SplitMix64) so fuzz failures are reproducible.
    struct SplitMix64: RandomNumberGenerator {
        private var state: UInt64
        init(seed: UInt64) { state = seed }
        mutating func next() -> UInt64 {
            state = state &+ 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }
}
