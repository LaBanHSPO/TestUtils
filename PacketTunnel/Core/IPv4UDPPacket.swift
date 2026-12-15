import Foundation
import TestKitShared

/// One parsed IPv4/UDP datagram (payload only; IP options are skipped).
public struct UDPPacket: Equatable, Sendable {
    public let sourceAddress: [UInt8]
    public let destinationAddress: [UInt8]
    public let sourcePort: UInt16
    public let destinationPort: UInt16
    public let payload: [UInt8]

    public init(
        sourceAddress: [UInt8],
        destinationAddress: [UInt8],
        sourcePort: UInt16,
        destinationPort: UInt16,
        payload: [UInt8]
    ) {
        self.sourceAddress = sourceAddress
        self.destinationAddress = destinationAddress
        self.sourcePort = sourcePort
        self.destinationPort = destinationPort
        self.payload = payload
    }

    /// The reversed packet, used to send a reply to the client.
    public func reversed() -> UDPPacket {
        UDPPacket(
            sourceAddress: destinationAddress,
            destinationAddress: sourceAddress,
            sourcePort: destinationPort,
            destinationPort: sourcePort,
            payload: payload
        )
    }
}

/// IPv4 + UDP parsing and building with correct header checksums.
///
/// Parsing ignores anything that is not a whole, unfragmented IPv4/UDP packet;
/// the read loop drops those silently. Building always emits a 20-byte IPv4
/// header (no options), TTL 64, and a UDP checksum computed over the
/// pseudo-header (a computed value of 0 is transmitted as 0xFFFF).
public enum IPv4UDPPacket {
    public static let ipv4HeaderLength = 20
    public static let udpHeaderLength = 8
    public static let udpProtocol: UInt8 = 17
    /// Largest UDP payload that fits in one IPv4 datagram (65535 - 20 - 8).
    public static let maxUDPPayload = Int(UInt16.max) - ipv4HeaderLength - udpHeaderLength

    public static func parse(_ bytes: [UInt8]) -> UDPPacket? {
        guard bytes.count >= ipv4HeaderLength + udpHeaderLength else { return nil }
        let version = bytes[0] >> 4
        guard version == 4 else { return nil }
        let ihl = Int(bytes[0] & 0x0F)
        guard ihl >= 5 else { return nil }
        let headerLength = ihl * 4
        guard bytes.count >= headerLength + udpHeaderLength else { return nil }

        guard let totalLength16 = DNSWireFormat.readUInt16(bytes, at: 2) else { return nil }
        let totalLength = Int(totalLength16)
        guard totalLength >= headerLength + udpHeaderLength, totalLength <= bytes.count else { return nil }

        guard let flagsAndFragment = DNSWireFormat.readUInt16(bytes, at: 6) else { return nil }
        let isFragmented = (flagsAndFragment & 0x2000) != 0 || (flagsAndFragment & 0x1FFF) != 0
        guard !isFragmented else { return nil }

        guard bytes[9] == udpProtocol else { return nil }

        let sourceAddress = Array(bytes[12..<16])
        let destinationAddress = Array(bytes[16..<20])

        let udpOffset = headerLength
        guard let sourcePort = DNSWireFormat.readUInt16(bytes, at: udpOffset),
              let destinationPort = DNSWireFormat.readUInt16(bytes, at: udpOffset + 2),
              let udpLength16 = DNSWireFormat.readUInt16(bytes, at: udpOffset + 4)
        else { return nil }
        let udpLength = Int(udpLength16)
        guard udpLength >= udpHeaderLength, udpOffset + udpLength <= totalLength else { return nil }

        let payload = Array(bytes[(udpOffset + udpHeaderLength)..<(udpOffset + udpLength)])
        return UDPPacket(
            sourceAddress: sourceAddress,
            destinationAddress: destinationAddress,
            sourcePort: sourcePort,
            destinationPort: destinationPort,
            payload: payload
        )
    }

    public static func build(_ packet: UDPPacket) -> [UInt8] {
        precondition(packet.sourceAddress.count == 4 && packet.destinationAddress.count == 4)

        let udpLength = udpHeaderLength + packet.payload.count
        let totalLength = ipv4HeaderLength + udpLength
        precondition(totalLength <= Int(UInt16.max))

        var header: [UInt8] = []
        header.reserveCapacity(ipv4HeaderLength)
        header.append(0x45) // version 4, IHL 5
        header.append(0x00) // DSCP/ECN
        DNSWireFormat.appendUInt16(UInt16(totalLength), to: &header)
        DNSWireFormat.appendUInt16(0, to: &header) // identification
        DNSWireFormat.appendUInt16(0, to: &header) // flags / fragment offset
        header.append(64)                          // TTL
        header.append(udpProtocol)
        DNSWireFormat.appendUInt16(0, to: &header) // checksum placeholder
        header.append(contentsOf: packet.sourceAddress)
        header.append(contentsOf: packet.destinationAddress)

        let headerChecksum = internetChecksum(header)
        header[10] = UInt8(headerChecksum >> 8)
        header[11] = UInt8(headerChecksum & 0xFF)

        var udp: [UInt8] = []
        udp.reserveCapacity(udpHeaderLength)
        DNSWireFormat.appendUInt16(packet.sourcePort, to: &udp)
        DNSWireFormat.appendUInt16(packet.destinationPort, to: &udp)
        DNSWireFormat.appendUInt16(UInt16(udpLength), to: &udp)
        DNSWireFormat.appendUInt16(0, to: &udp) // checksum placeholder

        var pseudoHeader: [UInt8] = []
        pseudoHeader.append(contentsOf: packet.sourceAddress)
        pseudoHeader.append(contentsOf: packet.destinationAddress)
        pseudoHeader.append(0)
        pseudoHeader.append(udpProtocol)
        DNSWireFormat.appendUInt16(UInt16(udpLength), to: &pseudoHeader)

        var checksumInput = pseudoHeader
        checksumInput.append(contentsOf: udp)
        checksumInput.append(contentsOf: packet.payload)

        var udpChecksum = internetChecksum(checksumInput)
        if udpChecksum == 0 { udpChecksum = 0xFFFF }
        udp[6] = UInt8(udpChecksum >> 8)
        udp[7] = UInt8(udpChecksum & 0xFF)

        return header + udp + packet.payload
    }

    /// One's complement checksum over 16-bit big-endian words (RFC 1071).
    public static func internetChecksum(_ bytes: [UInt8]) -> UInt16 {
        var sum: UInt32 = 0
        var index = 0
        while index + 1 < bytes.count {
            sum += UInt32(bytes[index]) << 8 | UInt32(bytes[index + 1])
            index += 2
        }
        if index < bytes.count {
            sum += UInt32(bytes[index]) << 8
        }
        while sum >> 16 != 0 {
            sum = (sum & 0xFFFF) + (sum >> 16)
        }
        return UInt16(~sum & 0xFFFF)
    }

    /// True when the header's checksum field is consistent.
    public static func hasValidIPv4Checksum(_ bytes: [UInt8]) -> Bool {
        guard bytes.count >= ipv4HeaderLength else { return false }
        let ihl = Int(bytes[0] & 0x0F)
        guard ihl >= 5, bytes.count >= ihl * 4 else { return false }
        return internetChecksum(Array(bytes[0..<(ihl * 4)])) == 0
    }

    /// True when the UDP checksum (pseudo-header included) is consistent. A
    /// zero checksum field means "not computed" for IPv4 and is treated as valid.
    public static func hasValidUDPChecksum(_ bytes: [UInt8]) -> Bool {
        guard let packet = parse(bytes) else { return false }
        let ihl = Int(bytes[0] & 0x0F)
        let udpOffset = ihl * 4
        guard udpOffset + 8 <= bytes.count else { return false }
        let checksum = UInt16(bytes[udpOffset + 6]) << 8 | UInt16(bytes[udpOffset + 7])
        if checksum == 0 { return true }
        let udpLength = Int(UInt16(bytes[udpOffset + 4]) << 8 | UInt16(bytes[udpOffset + 5]))
        guard udpOffset + udpLength <= bytes.count else { return false }
        var input: [UInt8] = packet.sourceAddress + packet.destinationAddress + [0, udpProtocol]
        DNSWireFormat.appendUInt16(UInt16(udpLength), to: &input)
        input.append(contentsOf: bytes[udpOffset..<(udpOffset + udpLength)])
        return internetChecksum(input) == 0
    }
}
