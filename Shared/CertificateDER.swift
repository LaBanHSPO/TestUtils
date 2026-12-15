import Foundation

/// A tiny DER encoder: just enough X.509 to build the root CA and leaves.
///
/// Keeping this in the project (instead of a package) means the shared core has
/// no SwiftPM dependencies at all, which keeps the test bundle linkage simple
/// and the attack surface small: every byte written here is covered by tests.
enum DER {
    // MARK: Primitives

    static func length(_ count: Int) -> [UInt8] {
        if count < 0x80 { return [UInt8(count)] }
        var value = count
        var bytes: [UInt8] = []
        while value > 0 {
            bytes.insert(UInt8(value & 0xFF), at: 0)
            value >>= 8
        }
        return [0x80 | UInt8(bytes.count)] + bytes
    }

    static func tlv(_ tag: UInt8, _ content: [UInt8]) -> [UInt8] {
        [tag] + length(content.count) + content
    }

    static func sequence(_ content: [UInt8]) -> [UInt8] { tlv(0x30, content) }
    static func set(_ content: [UInt8]) -> [UInt8] { tlv(0x31, content) }
    static func octetString(_ content: [UInt8]) -> [UInt8] { tlv(0x04, content) }
    static func oid(_ content: [UInt8]) -> [UInt8] { tlv(0x06, content) }
    static func utf8String(_ string: String) -> [UInt8] { tlv(0x0C, Array(string.utf8)) }
    static func boolean(_ value: Bool) -> [UInt8] { tlv(0x01, [value ? 0xFF : 0x00]) }

    static func integer(_ content: [UInt8]) -> [UInt8] {
        var bytes = content
        if bytes.isEmpty { bytes = [0] }
        // Positive integers must not have the sign bit set.
        if bytes[0] & 0x80 != 0 {
            bytes.insert(0, at: 0)
        }
        return tlv(0x02, bytes)
    }

    static func integer(_ value: Int) -> [UInt8] {
        var bytes: [UInt8] = []
        var remaining = value
        repeat {
            bytes.insert(UInt8(remaining & 0xFF), at: 0)
            remaining >>= 8
        } while remaining > 0
        return integer(bytes)
    }

    static func bitString(_ bytes: [UInt8], unusedBits: UInt8 = 0) -> [UInt8] {
        tlv(0x03, [unusedBits] + bytes)
    }

    /// Context-specific constructed tag, e.g. `[3] EXPLICIT`.
    static func contextConstructed(_ tag: UInt8, _ content: [UInt8]) -> [UInt8] {
        tlv(0xA0 | tag, content)
    }

    /// Context-specific primitive tag, e.g. a `GeneralName` dNSName `[2]`.
    static func contextPrimitive(_ tag: UInt8, _ content: [UInt8]) -> [UInt8] {
        tlv(0x80 | tag, content)
    }

    static func utcTime(_ date: Date) -> [UInt8] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyMMddHHmmss'Z'"
        return tlv(0x17, Array(formatter.string(from: date).utf8))
    }

    // MARK: Object identifiers (content bytes only)

    enum OID {
        static let commonName: [UInt8] = [0x55, 0x04, 0x03] // 2.5.4.3
        static let ecPublicKey: [UInt8] = [0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01] // 1.2.840.10045.2.1
        static let prime256v1: [UInt8] = [0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07] // 1.2.840.10045.3.1.7
        static let ecdsaWithSHA256: [UInt8] = [0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02] // 1.2.840.10045.4.3.2
        static let basicConstraints: [UInt8] = [0x55, 0x1D, 0x13] // 2.5.29.19
        static let keyUsage: [UInt8] = [0x55, 0x1D, 0x0F] // 2.5.29.15
        static let extendedKeyUsage: [UInt8] = [0x55, 0x1D, 0x25] // 2.5.29.37
        static let subjectAlternativeName: [UInt8] = [0x55, 0x1D, 0x11] // 2.5.29.17
        static let subjectKeyIdentifier: [UInt8] = [0x55, 0x1D, 0x0E] // 2.5.29.14
        static let authorityKeyIdentifier: [UInt8] = [0x55, 0x1D, 0x23] // 2.5.29.35
        static let serverAuth: [UInt8] = [0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x01] // 1.3.6.1.5.5.7.3.1
    }

    // MARK: Structures

    /// One X.509 extension: OID, critical flag, DER-encoded value.
    struct Extension {
        let oid: [UInt8]
        let critical: Bool
        let value: [UInt8]

        func encoded() -> [UInt8] {
            var body: [UInt8] = []
            body += DER.oid(oid)
            if critical {
                body += DER.boolean(true)
            }
            body += DER.octetString(value)
            return DER.sequence(body)
        }
    }

    /// A distinguished name with exactly one common name RDN.
    static func commonName(_ value: String) -> [UInt8] {
        let attribute = sequence(oid(OID.commonName) + utf8String(value))
        let rdn = set(attribute)
        return sequence(rdn)
    }

    /// SubjectPublicKeyInfo for an uncompressed P-256 point (0x04 || X || Y).
    static func subjectPublicKeyInfo(point: [UInt8]) -> [UInt8] {
        let algorithm = sequence(oid(OID.ecPublicKey) + oid(OID.prime256v1))
        return sequence(algorithm + bitString(point))
    }

    /// PKCS#8 wrapper around the X9.63 private key representation from Security.
    static func pkcs8PrivateKey(x963: Data) -> [UInt8] {
        let bytes = [UInt8](x963)
        let scalar = bytes.count >= 32 ? Array(bytes.suffix(32)) : bytes
        let publicPoint = bytes.count >= 65 ? Array(bytes.prefix(65)) : []

        let parameters = contextConstructed(0, oid(OID.prime256v1))
        let publicKey = contextConstructed(1, bitString(publicPoint))
        let ecPrivateKey = sequence(integer(1) + octetString(scalar) + parameters + publicKey)
        let algorithm = sequence(oid(OID.ecPublicKey) + oid(OID.prime256v1))
        return sequence(integer(0) + algorithm + octetString(ecPrivateKey))
    }
}
