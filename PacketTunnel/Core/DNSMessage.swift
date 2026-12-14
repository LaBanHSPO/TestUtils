import Foundation
import TestKitShared

/// One question of a DNS message.
public struct DNSQuestion: Equatable, Sendable {
    public let name: String
    public let type: UInt16
    public let qclass: UInt16

    public init(name: String, type: UInt16, qclass: UInt16) {
        self.name = name
        self.type = type
        self.qclass = qclass
    }
}

/// One answer resource record, with raw rdata (4 or 16 bytes for A/AAAA).
public struct DNSAnswer: Equatable, Sendable {
    public let type: UInt16
    public let ttl: UInt32
    public let rdata: [UInt8]

    public init(type: UInt16, ttl: UInt32, rdata: [UInt8]) {
        self.type = type
        self.ttl = ttl
        self.rdata = rdata
    }
}

/// A parsed DNS message, kept deliberately small: the tunnel only needs the
/// header, the questions, whether an EDNS0 OPT record is present, and the raw
/// question section for building responses.
///
/// Bounds rules: every index is checked, compression pointers may only point
/// backwards into the packet (which makes loops impossible; a visited set is
/// also kept), names are capped at 255 bytes, and a malformed packet returns
/// `nil` instead of crashing.
public struct DNSMessage {
    /// The exact question section bytes, so responses never re-encode names.
    public let questionSection: [UInt8]
    public let id: UInt16
    public let flags: UInt16
    public let questions: [DNSQuestion]
    public let hasOPTRecord: Bool
    /// UDP payload size advertised by the query's OPT record, if any.
    public let optUDPSize: UInt16?

    public init(
        questionSection: [UInt8],
        id: UInt16,
        flags: UInt16,
        questions: [DNSQuestion],
        hasOPTRecord: Bool,
        optUDPSize: UInt16?
    ) {
        self.questionSection = questionSection
        self.id = id
        self.flags = flags
        self.questions = questions
        self.hasOPTRecord = hasOPTRecord
        self.optUDPSize = optUDPSize
    }

    public var isResponse: Bool { flags & 0x8000 != 0 }
    public var opcode: UInt8 { UInt8((flags >> 11) & 0x0F) }
    public var rcode: UInt8 { UInt8(flags & 0x00_0F) }
    /// The single question, or nil when there are zero or several.
    public var question: DNSQuestion? { questions.count == 1 ? questions[0] : nil }

    // MARK: - Parsing

    public static func parse(_ data: Data) -> DNSMessage? {
        let bytes = [UInt8](data)
        guard bytes.count >= 12 else { return nil }

        func readUInt16(_ offset: Int) -> UInt16 {
            UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
        }

        let id = readUInt16(0)
        let flags = readUInt16(2)
        let questionCount = Int(readUInt16(4))
        let answerCount = Int(readUInt16(6))
        let authorityCount = Int(readUInt16(8))
        let additionalCount = Int(readUInt16(10))

        // Sanity caps: a real query has 1 question and 0-1 additional records.
        guard questionCount <= 32 else { return nil }
        let totalRecords = answerCount + authorityCount + additionalCount
        guard totalRecords <= 128 else { return nil }

        var offset = 12
        var questions: [DNSQuestion] = []
        questions.reserveCapacity(questionCount)
        for _ in 0..<questionCount {
            guard let decoded = decodeName(bytes, at: offset) else { return nil }
            let nameEnd = decoded.nextOffset
            guard nameEnd + 4 <= bytes.count else { return nil }
            let type = readUInt16(nameEnd)
            let qclass = readUInt16(nameEnd + 2)
            questions.append(DNSQuestion(name: decoded.name, type: type, qclass: qclass))
            offset = nameEnd + 4
        }
        let questionsEnd = offset

        var hasOPT = false
        var optSize: UInt16?
        var recordIndex = 0
        while recordIndex < totalRecords {
            guard let decoded = decodeName(bytes, at: offset) else { return nil }
            let rrOffset = decoded.nextOffset
            guard rrOffset + 10 <= bytes.count else { return nil }
            let type = readUInt16(rrOffset)
            let rrClass = readUInt16(rrOffset + 2)
            let rdLength = Int(readUInt16(rrOffset + 8))
            let rdStart = rrOffset + 10
            guard rdStart + rdLength <= bytes.count else { return nil }

            // Only records in the additional section can be OPT.
            if recordIndex >= answerCount + authorityCount, type == DNSTypeNumber.opt {
                guard !hasOPT else { return nil } // at most one OPT per message
                hasOPT = true
                optSize = rrClass
            }
            offset = rdStart + rdLength
            recordIndex += 1
        }

        return DNSMessage(
            questionSection: Array(bytes[12..<questionsEnd]),
            id: id,
            flags: flags,
            questions: questions,
            hasOPTRecord: hasOPT,
            optUDPSize: optSize
        )
    }

    /// Decodes a possibly-compressed name. Returns the name (labels joined with
    /// dots, trailing dot removed) and the offset just past the name in the
    /// original stream.
    static func decodeName(_ bytes: [UInt8], at start: Int) -> (name: String, nextOffset: Int)? {
        var labels: [String] = []
        var offset = start
        var nextOffset: Int?
        var visited = Set<Int>()
        var nameLength = 0
        var steps = 0

        while true {
            steps += 1
            guard steps <= 128 else { return nil }
            guard offset < bytes.count else { return nil }
            let lengthByte = bytes[offset]

            if lengthByte == 0 {
                offset += 1
                if nextOffset == nil { nextOffset = offset }
                break
            }

            if lengthByte & 0xC0 == 0xC0 {
                guard offset + 1 < bytes.count else { return nil }
                let pointer = Int(lengthByte & 0x3F) << 8 | Int(bytes[offset + 1])
                // Compression pointers must point strictly backwards; this one
                // rule alone makes loops impossible. The visited set is kept as
                // a second line of defence.
                guard pointer < offset, pointer < bytes.count, !visited.contains(pointer) else {
                    return nil
                }
                visited.insert(pointer)
                if nextOffset == nil { nextOffset = offset + 2 }
                offset = pointer
                continue
            }

            if lengthByte & 0xC0 != 0 { return nil } // reserved label type
            let labelLength = Int(lengthByte)
            guard labelLength <= 63, offset + 1 + labelLength <= bytes.count else { return nil }
            nameLength += labelLength + 1
            guard nameLength <= 255 else { return nil }
            let labelBytes = Array(bytes[(offset + 1)..<(offset + 1 + labelLength)])
            guard let label = String(bytes: labelBytes, encoding: .utf8) else { return nil }
            labels.append(label)
            offset += 1 + labelLength
        }

        guard let end = nextOffset else { return nil }
        return (labels.joined(separator: "."), end)
    }

    // MARK: - Building

    /// Builds a response for this query with the given rcode and answers.
    ///
    /// Header rules: QR=1, opcode and RD copied from the query, RA=1, CD
    /// copied, NSCOUNT=0. The question section is echoed byte-for-byte and the
    /// query's EDNS0 OPT record is replaced by a minimal one (UDP size 1232, no
    /// options) when the query had one — as the brief requires.
    public func response(rcode: UInt8, answers: [DNSAnswer]) -> Data {
        var output: [UInt8] = []
        output.reserveCapacity(questionSection.count + answers.count * 32 + 32)

        DNSWireFormat.appendUInt16(id, to: &output)
        var outputFlags: UInt16 = 0x8000                       // QR
        outputFlags |= flags & 0x7900                          // opcode + RD
        outputFlags |= flags & 0x0010                          // CD
        outputFlags |= 0x0080                                  // RA
        outputFlags |= UInt16(rcode & 0x0F)
        DNSWireFormat.appendUInt16(outputFlags, to: &output)
        DNSWireFormat.appendUInt16(UInt16(questions.count), to: &output)
        DNSWireFormat.appendUInt16(UInt16(answers.count), to: &output)
        DNSWireFormat.appendUInt16(0, to: &output)
        DNSWireFormat.appendUInt16(hasOPTRecord ? 1 : 0, to: &output)

        output.append(contentsOf: questionSection)

        for answer in answers {
            // Name pointer to the first question name at offset 12.
            output.append(0xC0)
            output.append(0x0C)
            DNSWireFormat.appendUInt16(answer.type, to: &output)
            DNSWireFormat.appendUInt16(1, to: &output) // class IN
            DNSWireFormat.appendUInt32(answer.ttl, to: &output)
            DNSWireFormat.appendUInt16(UInt16(answer.rdata.count), to: &output)
            output.append(contentsOf: answer.rdata)
        }

        if hasOPTRecord {
            // Root name, type OPT (41), UDP size 1232, ttl 0, no options.
            output.append(contentsOf: [0x00, 0x00, 0x29, 0x04, 0xD0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        }

        return Data(output)
    }

    /// Answers a mapped host: A for A queries, AAAA for AAAA queries, and an
    /// empty NOERROR for everything else (including type 65 / HTTPS, whose real
    /// answer would carry the real IP in `ipv4hint`).
    public func answered(
        ipv4: String?,
        ipv6: String?,
        ttl: UInt32 = TestKitConstants.dnsTTL
    ) -> Data {
        var answers: [DNSAnswer] = []
        if let question {
            switch question.type {
            case DNSTypeNumber.a:
                if let ipv4, let bytes = IPValidator.ipv4Bytes(ipv4) {
                    answers.append(DNSAnswer(type: DNSTypeNumber.a, ttl: ttl, rdata: bytes))
                }
            case DNSTypeNumber.aaaa:
                if let ipv6, let bytes = IPValidator.ipv6Bytes(ipv6) {
                    answers.append(DNSAnswer(type: DNSTypeNumber.aaaa, ttl: ttl, rdata: bytes))
                }
            default:
                break
            }
        }
        return response(rcode: 0, answers: answers)
    }

    public func emptyNoErrorResponse() -> Data {
        response(rcode: 0, answers: [])
    }

    public func servFailResponse() -> Data {
        response(rcode: 2, answers: [])
    }

    public func formErrResponse() -> Data {
        response(rcode: 1, answers: [])
    }
}

/// Big-endian helpers shared by the DNS and IPv4/UDP codecs.
enum DNSWireFormat {
    static func appendUInt16(_ value: UInt16, to output: inout [UInt8]) {
        output.append(UInt8(value >> 8))
        output.append(UInt8(value & 0xFF))
    }

    static func appendUInt32(_ value: UInt32, to output: inout [UInt8]) {
        output.append(UInt8((value >> 24) & 0xFF))
        output.append(UInt8((value >> 16) & 0xFF))
        output.append(UInt8((value >> 8) & 0xFF))
        output.append(UInt8(value & 0xFF))
    }

    static func readUInt16(_ bytes: [UInt8], at offset: Int) -> UInt16? {
        guard offset >= 0, offset + 2 <= bytes.count else { return nil }
        return UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
    }
}
